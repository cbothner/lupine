import Foundation

enum LedgerBooking {
    private struct Lot {
        var units: LedgerAmount
        var cost: LedgerLotCost
    }

    static func finish(_ document: inout LedgerDocument, checks: [LedgerCheck], method: String? = nil) {
        let ordered = document.transactions.enumerated().sorted {
            ($0.element.date, $0.element.source?.line ?? 0, $0.offset) < ($1.element.date, $1.element.source?.line ?? 0, $1.offset)
        }.map(\.element)
        var inventories: [String: [Lot]] = [:]
        document.transactions = ordered.compactMap { original in
            var tx = original
            var changes: [String: [Lot]] = [:]
            // Reductions may consume only lots from before this transaction. In particular, an
            // augmentation on another line of a split cannot be matched by the reduction.
            for i in tx.postings.indices {
                var posting = tx.postings[i]
                guard let units = posting.units else { continue }
                if let cost = posting.cost {
                    var lots = changes[posting.account] ?? inventories[posting.account] ?? []
                    let booking = document.accounts[posting.account]?.booking ?? method ?? document.booking.method
                    let isReduction = booking != "NONE" && lots.contains { $0.units.currency == units.currency && oppositeSigns($0.units.number, units.number) }
                    if isReduction {
                        guard let positions = book(units, cost, method: booking, lots: &lots) else {
                            notice(&document, tx, "Could not book lots for \(posting.account) (\(booking)); transaction omitted.")
                            return nil
                        }
                        changes[posting.account] = lots
                        posting.positions = positions
                        posting.reducesLot = true
                    } else if let rate = cost.rate(for: units) {
                        guard !cost.merge, units.number != 0, rate.number >= 0 else {
                            notice(&document, tx, "Invalid lot augmentation for \(posting.account); transaction omitted.")
                            return nil
                        }
                        posting.positions = [.init(units: units, cost: .init(rate: rate, date: cost.date ?? tx.date, label: cost.label))]
                    }
                } else {
                    posting.positions = [.init(units: units, cost: nil)]
                }
                tx.postings[i] = posting
            }
            let tolerance = tolerances(tx, options: document.booking)
            guard balance(&tx, tolerances: tolerance, fallback: document.booking.tolerance["*"] ?? 0) else {
                notice(&document, tx, "Could not infer missing amounts; transaction omitted.")
                return nil
            }
            for posting in tx.postings where posting.cost != nil && !posting.reducesLot {
                var lots = changes[posting.account] ?? inventories[posting.account] ?? []
                for position in posting.positions {
                    if let cost = position.cost { augment(position.units, cost: cost, lots: &lots) }
                }
                changes[posting.account] = lots
            }
            for (account, lots) in changes { inventories[account] = lots }
            let residual = imbalance(tx, tolerances: tolerance, fallback: document.booking.tolerance["*"] ?? 0)
            if !residual.isEmpty {
                notice(&document, tx, "Transaction does not balance: \(residual.map(\.source).joined(separator: ", ")).")
            }
            return tx
        }
        if !checks.isEmpty { applyChecks(checks, to: &document) }
        if document.booking.implicitPrices { addImplicitPrices(to: &document) }
        if !document.booking.autoOpenParents.isEmpty { openSubaccounts(in: &document) }
    }

    private static func oppositeSigns(_ a: Decimal, _ b: Decimal) -> Bool {
        (a > 0 && b < 0) || (a < 0 && b > 0)
    }

    private static func augment(_ units: LedgerAmount, cost: LedgerLotCost, lots: inout [Lot]) {
        if let i = lots.firstIndex(where: { $0.units.currency == units.currency && $0.cost == cost }) {
            lots[i].units.number += units.number
            if lots[i].units.number == 0 { lots.remove(at: i) }
        } else { lots.append(.init(units: units, cost: cost)) }
    }

    private static func book(_ units: LedgerAmount, _ spec: LedgerCostSpec, method: String, lots: inout [Lot]) -> [LedgerPosition]? {
        guard !spec.merge, method != "AVERAGE", units.number != 0 else { return nil }
        let rate = spec.rate(for: units)
        var candidates = lots.indices.filter { i in
            guard lots[i].units.currency == units.currency, oppositeSigns(lots[i].units.number, units.number) else { return false }
            let lot = lots[i].cost
            return (rate == nil || rate == lot.rate) && (spec.currency == nil || spec.currency == lot.rate.currency)
                && (spec.date == nil || spec.date == lot.date) && (spec.label == nil || spec.label == lot.label)
        }
        guard !candidates.isEmpty else { return nil }
        if spec.currency == nil, Set(candidates.map { lots[$0].cost.rate.currency }).count > 1 { return nil }
        let quantity = abs(units.number)
        switch method {
        case "FIFO": candidates.sort { (lots[$0].cost.date, $0) < (lots[$1].cost.date, $1) }
        case "LIFO": candidates.sort { (lots[$0].cost.date, $0) > (lots[$1].cost.date, $1) }
        case "HIFO": candidates.sort { lots[$0].cost.rate.number > lots[$1].cost.rate.number }
        case "STRICT_WITH_SIZE", "STRICT":
            let available = candidates.reduce(Decimal.zero) { $0 + abs(lots[$1].units.number) }
            if candidates.count > 1 && available != quantity {
                let exact = candidates.filter { abs(lots[$0].units.number) == quantity }
                guard method == "STRICT_WITH_SIZE", exact.count == 1 else { return nil }
                candidates = exact
            }
        default: return nil
        }
        var remaining = units.number
        var positions: [LedgerPosition] = []
        for i in candidates where remaining != 0 {
            let size = min(abs(remaining), abs(lots[i].units.number)) * (remaining < 0 ? -1 : 1)
            var part = units
            part.number = size
            positions.append(.init(units: part, cost: lots[i].cost))
            lots[i].units.number += size
            remaining -= size
        }
        guard remaining == 0 else { return nil }
        lots.removeAll { $0.units.number == 0 }
        return positions
    }

    private static func balance(_ tx: inout LedgerTransaction, tolerances: [String: Decimal], fallback: Decimal) -> Bool {
        guard tx.postings.contains(where: { $0.positions.isEmpty }) else { return true }
        var remaining: [String: Decimal] = [:]
        for weight in tx.postings.flatMap(\.weights) { remaining[weight.currency, default: 0] += weight.number }
        var claimed: Set<String> = []
        var bare: Int?
        var resolved: [Int: [LedgerPosting]] = [:]
        for i in tx.postings.indices where tx.postings[i].positions.isEmpty {
            var post = tx.postings[i]
            if let units = post.units, let spec = post.cost {
                let unclaimed = remaining.keys.filter { !claimed.contains($0) }
                let currency = spec.currency ?? (unclaimed.count == 1 ? unclaimed.first : nil)
                guard !spec.merge, let currency, units.number != 0,
                      let residual = remaining[currency], claimed.insert(currency).inserted else { return false }
                let basis = LedgerMath.booked(-residual / units.number)
                guard basis >= 0 else { return false }
                post.positions = [.init(units: units, cost: .init(rate: .init(number: basis, currency: currency), date: spec.date ?? tx.date, label: spec.label))]
                resolved[i] = [post]
            } else if let code = post.currencyHint {
                guard let residual = remaining[code], claimed.insert(code).inserted else { return false }
                resolved[i] = inferredUnits(post, currency: code, residual: residual, tolerance: tolerances[code] ?? fallback)
            } else {
                guard bare == nil else { return false }
                bare = i
            }
        }
        if let bare {
            let codes = remaining.keys.filter { !claimed.contains($0) }.sorted()
            guard !codes.isEmpty else { return false }
            resolved[bare] = codes.flatMap { inferredUnits(tx.postings[bare], currency: $0, residual: remaining[$0]!, tolerance: tolerances[$0] ?? fallback) }
        }
        tx.postings = tx.postings.enumerated().flatMap { resolved[$0.offset] ?? [$0.element] }
        return true
    }

    private static func inferredUnits(_ posting: LedgerPosting, currency: String, residual: Decimal, tolerance: Decimal) -> [LedgerPosting] {
        guard residual != 0 else { return [] }
        var number = -residual
        let quantum = tolerance * 2
        if quantum > 0, quantum * Decimal(sign: .plus, exponent: -quantum.exponent, significand: 1) < 10_000 {
            var unrounded = number
            NSDecimalRound(&number, &unrounded, -quantum.exponent, .bankers)
        }
        var post = posting
        let units = LedgerAmount(number: number, currency: currency)
        post.units = units
        post.positions = [.init(units: units, cost: nil)]
        return [post]
    }

    private static func tolerances(_ tx: LedgerTransaction, options: LedgerBookingOptions) -> [String: Decimal] {
        var result = options.tolerance
        var byCost: [String: Decimal] = [:]
        for posting in tx.postings {
            guard let code = posting.units?.currency, let places = posting.unitPlaces, places > 0 else { continue }
            let tolerance = Decimal(sign: .plus, exponent: -places, significand: 1) * options.toleranceMultiplier
            result[code] = max(result[code, default: 0], tolerance)
            if options.inferToleranceFromCost {
                if let cost = posting.cost, let code = cost.currency {
                    let limit = [cost.per, cost.total].compactMap { $0 }.map { $0 * tolerance }.min() ?? Decimal(0.5)
                    byCost[code, default: 0] += min(limit, Decimal(0.5))
                }
                if let price = posting.unitPrice { byCost[price.currency, default: 0] += min(Decimal(0.5), tolerance * price.number) }
            }
        }
        for (code, tolerance) in byCost { result[code] = max(result[code, default: 0], tolerance) }
        return result
    }

    private static func imbalance(_ tx: LedgerTransaction, tolerances: [String: Decimal], fallback: Decimal) -> [LedgerAmount] {
        var totals = LedgerTotals()
        var magnitude: [String: Decimal] = [:]
        for weight in tx.postings.flatMap(\.weights) {
            totals.add(weight)
            magnitude[weight.currency] = max(magnitude[weight.currency, default: 0], abs(weight.number))
        }
        return totals.amounts(preferred: nil).filter { amount in
            let epsilon = magnitude[amount.currency, default: 0] * Decimal(sign: .plus, exponent: -27, significand: 1)
            return abs(amount.number) > max(tolerances[amount.currency] ?? fallback, epsilon)
        }
    }

    private static func addImplicitPrices(to document: inout LedgerDocument) {
        struct Key: Hashable { let date: Date; let base: String; let quote: LedgerAmount }
        var seen: Set<Key> = []
        for transaction in document.transactions {
            for posting in transaction.postings {
                guard let units = posting.units else { continue }
                let price = posting.unitPrice ?? (posting.reducesLot ? nil : posting.positions.first?.cost?.rate)
                guard let price, seen.insert(.init(date: transaction.date, base: units.currency, quote: price)).inserted else { continue }
                document.prices.append(.init(date: transaction.date, currency: units.currency, quote: price, implicit: true))
            }
        }
    }

    private static func openSubaccounts(in document: inout LedgerDocument) {
        let parents = document.booking.autoOpenParents.sorted { $0.count > $1.count }
        for name in Array(document.accounts.keys) where document.accounts[name]?.opened == nil {
            if let parent = parents.first(where: { name.hasPrefix($0 + ":") }), var inherited = document.accounts[parent], inherited.opened != nil {
                inherited.name = name
                inherited.closed = document.accounts[name]?.closed
                document.accounts[name] = inherited
            }
        }
    }

    private static func notice(_ document: inout LedgerDocument, _ tx: LedgerTransaction, _ message: String) {
        if let source = tx.source {
            document.notices.append(.init(path: source.path, line: source.line, message: message))
        }
    }

    private static func applyChecks(_ checks: [LedgerCheck], to document: inout LedgerDocument) {
        struct Pad {
            var check: LedgerCheck
            var source: String
            var used: Set<String> = []
        }
        var pads: [String: Pad] = [:]
        var balances: [String: LedgerTotals] = [:]
        var costed: [String: Set<String>] = [:]
        var index = 0
        var generated: [LedgerTransaction] = []
        let ordered = checks.enumerated().sorted { lhs, rhs in
            if lhs.element.date != rhs.element.date { return lhs.element.date < rhs.element.date }
            func isPad(_ check: LedgerCheck) -> Bool { if case .pad = check.kind { return true }; return false }
            if isPad(lhs.element) != isPad(rhs.element) { return isPad(lhs.element) }
            return lhs.offset < rhs.offset
        }.map(\.element)
        for check in ordered {
            while index < document.transactions.count && document.transactions[index].date < check.date {
                for posting in document.transactions[index].postings {
                    if let units = posting.units {
                        balances[posting.account, default: .init()].add(units)
                        if posting.cost != nil { costed[posting.account, default: []].insert(units.currency) }
                    }
                }
                index += 1
            }
            switch check.kind {
            case .pad(let source):
                pads[check.account] = .init(check: check, source: source)
            case .balance(let desired, let explicit, let places):
                let tolerance = explicit ?? (places > 0 ? Decimal(sign: .plus, exponent: -places, significand: 1) * document.booking.toleranceMultiplier * 2 : 0)
                let actual = balances.reduce(Decimal.zero) { sum, element in
                    LedgerDocument.contains(element.key, in: check.account) ? sum + element.value.values[desired.currency, default: 0] : sum
                }
                let difference = desired.number - actual
                var passed = true
                var recordedActual: Decimal? = nil
                if abs(difference) > tolerance {
                    let containsLots = costed.contains { LedgerDocument.contains($0.key, in: check.account) && $0.value.contains(desired.currency) }
                    if var pad = pads[check.account], !containsLots, pad.used.insert(desired.currency).inserted,
                       !LedgerDocument.contains(pad.source, in: check.account) {
                        pads[check.account] = pad
                        let a = LedgerAmount(number: difference, currency: desired.currency)
                        let b = LedgerAmount(number: -difference, currency: desired.currency)
                        balances[check.account, default: .init()].add(a)
                        balances[pad.source, default: .init()].add(b)
                        generated.append(.init(id: "pad:\(pad.check.path):\(pad.check.line):\(desired.currency)", date: pad.check.date,
                            flag: "P", payee: "", narration: "Balance adjustment", tags: [], postings: [
                                .init(account: check.account, units: a, positions: [.init(units: a, cost: nil)]),
                                .init(account: pad.source, units: b, positions: [.init(units: b, cost: nil)])
                            ], source: nil))
                    } else {
                        passed = false
                        recordedActual = actual
                        document.notices.append(.init(path: check.path, line: check.line, message:
                            "\(check.account) has \(actual) \(desired.currency); expected \(desired.source)."))
                    }
                }
                document.balanceAssertions.append(.init(
                    date: check.date,
                    account: check.account,
                    amount: desired,
                    tolerance: explicit,
                    passed: passed,
                    actual: recordedActual,
                    path: check.path,
                    line: check.line
                ))
            }
        }
        document.transactions.append(contentsOf: generated)
        document.transactions.sort { $0.date < $1.date }
    }
}
