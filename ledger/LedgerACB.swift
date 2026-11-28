import Foundation

/// A reporting-only pool. Source transactions always retain their Beancount lot costs.
struct LedgerACB {
    struct Pool {
        var units: Decimal = 0
        var basis: Decimal = 0
    }

    var positions: [String: [String: Decimal]] = [:] // account → commodity → units
    var pools: [String: Pool] = [:]
    var realized = LedgerTotals()
    var issue: String?

    static func accountChoices(in document: LedgerDocument) -> [String] {
        var paths = document.acb.accountRoots
        for tx in document.transactions {
            for post in tx.postings {
                guard let amount = post.units, !LedgerFormat.isMoney(amount.currency), !document.operatingCurrencies.contains(amount.currency),
                      document.category(of: post.account) == .assets else { continue }
                var parts = post.account.split(separator: ":")
                while parts.count > 1 {
                    paths.insert(parts.joined(separator: ":"))
                    parts.removeLast()
                }
            }
        }
        return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func suggestedAccounts(in document: LedgerDocument) -> Set<String> {
        if !document.acb.accountRoots.isEmpty { return document.acb.accountRoots }
        return Set(document.acb.openingValues.compactMap { row in
            guard let account = row.account else { return nil }
            let parts = account.split(separator: ":")
            if let index = parts.firstIndex(where: { $0.caseInsensitiveCompare("Taxable") == .orderedSame }) {
                return parts[...index].joined(separator: ":")
            }
            return account
        })
    }

    static func analyze(_ document: LedgerDocument, period: LedgerPeriod, roots: Set<String>, prices: inout LedgerPriceBook) -> Self {
        var result = Self()
        guard !roots.isEmpty else { result.issue = "Select taxable accounts."; return result }
        guard document.acb.residencyDates.count <= 1 else { result.issue = "Expected one ACB residency date."; return result }
        let residency = document.acb.residencyDates.first
        if let residency, residency > period.end {
            result.issue = "ACB starts on \(LedgerDates.iso(residency))."
            return result
        }
        var included: [String: Bool] = [:]
        func contains(_ account: String) -> Bool {
            if let cached = included[account] { return cached }
            let match = roots.contains { LedgerDocument.contains(account, in: $0) }
            included[account] = match
            return match
        }
        let capitalRoot = document.root(for: .income) + ":ReturnOfCapital:Taxable:"
        var appliedOpening = false
        for tx in document.transactions where tx.date <= period.end {
            if Task.isCancelled { return result }
            if let residency, tx.date >= residency, !appliedOpening {
                if !result.applyOpening(document.acb.openingValues, date: residency, contains: contains, prices: &prices) { return result }
                appliedOpening = true
            }
            let before = residency.map { tx.date < $0 } ?? false
            let keepRealized = period.includes(tx.date)
            let selected = tx.postings.filter { posting in
                guard let amount = posting.units, amount.number != 0 else { return false }
                return contains(posting.account) && !prices.isMoney(amount.currency)
            }
            let narration = tx.narration.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !selected.isEmpty, ["rounding adjustment", "opening precision adjustment"].contains(narration) {
                result.issue = "\(LedgerDates.iso(tx.date)): a legacy share rounding adjustment changes basis."
                return result
            }
            let isSplit = narration.contains("split") && tx.postings.allSatisfy {
                document.category(of: $0.account) == .assets || $0.account == document.booking.rounding ||
                (document.category(of: $0.account) == .equity && $0.cost == nil && $0.price == nil && $0.units.map { !prices.isMoney($0.currency) } == true)
            }
            for (symbol, postings) in Dictionary(grouping: selected, by: { $0.units!.currency }) {
                var pool = result.pools[symbol, default: Pool()]
                let delta = postings.reduce(Decimal.zero) { $0 + $1.units!.number }
                let mixed = postings.contains { $0.units!.number > 0 } && postings.contains { $0.units!.number < 0 }
                func fail(_ message: String) -> Self {
                    result.issue = "\(LedgerDates.iso(tx.date)) · \(symbol): \(message)"
                    return result
                }
                if mixed && (isSplit || delta == 0) {
                    guard pool.units + delta >= 0 else { return fail("Split creates a negative quantity.") }
                    pool.units += delta
                } else if mixed {
                    return fail("An acquisition and a disposition are combined.")
                } else if delta > 0 {
                    for posting in postings where !before {
                        let amounts = posting.positions.contains { $0.cost != nil } ? posting.positions.map(\.atCost) :
                            posting.unitPrice.map { [LedgerAmount(number: posting.units!.number * $0.number, currency: $0.currency)] }
                        guard let amounts, let capital = cadTotal(amounts, on: tx.date, prices: &prices) else {
                            return fail("Acquisition needs a cost or price and a historical CAD rate.")
                        }
                        pool.basis += capital
                    }
                    pool.units += delta
                } else if delta < 0 {
                    let sold = -delta
                    guard pool.units > 0, sold <= pool.units else { return fail("Disposition exceeds pooled quantity.") }
                    if !before {
                        let proceeds = postings.compactMap { posting in
                            posting.unitPrice.map { LedgerAmount(number: -posting.units!.number * $0.number, currency: $0.currency) }
                        }
                        guard proceeds.count == postings.count, let cad = cadTotal(proceeds, on: tx.date, prices: &prices) else {
                            return fail("Disposition needs a sale price and a historical CAD rate.")
                        }
                        let disposed = sold == pool.units ? pool.basis : pool.basis * sold / pool.units
                        pool.basis -= disposed
                        if keepRealized { result.realized.add(.init(number: cad - disposed, currency: "CAD"), keepZero: true) }
                    }
                    pool.units -= sold
                }
                for posting in postings {
                    result.positions[posting.account, default: [:]][symbol, default: 0] += posting.units!.number
                }
                result.pools[symbol] = pool
            }
            if !before {
                for posting in tx.postings where posting.account.hasPrefix(capitalRoot) {
                    guard let units = posting.units, units.number != 0 else { continue }
                    let symbol = String(posting.account.split(separator: ":").last ?? "")
                    guard var pool = result.pools[symbol], pool.units > 0,
                          let rate = prices.rate(units.currency, "CAD", on: tx.date, use: .acb) else {
                        result.issue = "\(LedgerDates.iso(tx.date)) · \(symbol): return of capital needs a pooled holding and CAD rate."
                        return result
                    }
                    let amount = abs(units.number) * rate
                    let reduction = min(pool.basis, amount)
                    pool.basis -= reduction
                    result.pools[symbol] = pool
                    if keepRealized, amount > reduction { result.realized.add(.init(number: amount - reduction, currency: "CAD")) }
                }
            }
        }
        if let residency, !appliedOpening { _ = result.applyOpening(document.acb.openingValues, date: residency, contains: contains, prices: &prices) }
        return result
    }

    mutating private func applyOpening(_ entries: [LedgerOpeningValue], date: Date, contains: (String) -> Bool, prices: inout LedgerPriceBook) -> Bool {
        var totals: [String: Decimal] = [:]
        var quotes: [String: Decimal] = [:]
        var covered: [String: Set<String>] = [:]
        let snapshotTolerance = Decimal(sign: .plus, exponent: -4, significand: 5)
        for entry in entries where entry.date == date {
            if let account = entry.account, !contains(account) { continue }
            let symbol = entry.commodity
            guard let rate = prices.rate(entry.value.currency, "CAD", on: date, use: .acb) else {
                issue = "\(symbol): missing CAD rate at residency."
                return false
            }
            let cad = entry.value.number * rate
            if let account = entry.account {
                let units = positions[account]?[symbol] ?? 0
                if let observed = entry.observedQuantity, abs(units - observed) > snapshotTolerance {
                    issue = "\(symbol): opening units disagree with the residency snapshot."
                    return false
                }
                guard covered[symbol, default: []].insert(account).inserted, quotes[symbol] == nil, units != 0 || cad == 0 else {
                    issue = "\(symbol): inconsistent opening values at residency."
                    return false
                }
                totals[symbol, default: 0] += cad
            } else {
                guard quotes[symbol] == nil, totals[symbol] == nil else {
                    issue = "\(symbol): duplicate opening values at residency."
                    return false
                }
                quotes[symbol] = cad
            }
        }
        for symbol in pools.keys.sorted() {
            guard let pool = pools[symbol], pool.units > 0 else { continue }
            if let quote = quotes[symbol] { pools[symbol]?.basis = pool.units * quote }
            else {
                // A sourced three-decimal snapshot can omit an account row rounded to
                // zero. Keep that reconstructed quantity in the pool, but do not invent
                // a separate value. Material uncovered units still require an opening FMV.
                let uncovered = positions.reduce(Decimal.zero) { sum, account in
                    covered[symbol]?.contains(account.key) == true ? sum : sum + abs(account.value[symbol, default: 0])
                }
                guard let total = totals[symbol], uncovered <= snapshotTolerance else {
                    issue = "\(symbol): missing explicit opening value at residency."
                    return false
                }
                pools[symbol]?.basis = total
            }
        }
        return true
    }

    func gains(on date: Date, prices: inout LedgerPriceBook) -> [String: LedgerTotals] {
        guard issue == nil else { return [:] }
        return positions.mapValues { symbols in
            var totals = LedgerTotals()
            for (code, units) in symbols where units != 0 {
                guard let pool = pools[code], pool.units > 0, let rate = prices.rate(code, "CAD", on: date) else { continue }
                totals.add(.init(number: units * (rate - pool.basis / pool.units), currency: "CAD"), keepZero: true)
            }
            return totals
        }
    }

    private static func cadTotal(_ amounts: [LedgerAmount], on date: Date, prices: inout LedgerPriceBook) -> Decimal? {
        var total: Decimal = 0
        for amount in amounts {
            guard let rate = prices.rate(amount.currency, "CAD", on: date, use: .acb) else { return nil }
            total += amount.number * rate
        }
        return total
    }
}
