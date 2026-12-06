import Foundation

struct LedgerAccountRow: Identifiable, Sendable {
    let path: String
    let totals: LedgerTotals
    let gains: LedgerTotals
    let children: [LedgerAccountRow]
    let currencies: Set<String>
    var hasDirectActivity = false

    var id: String { path }
    var label: String { LedgerAccountNames.short(path) }
}

enum LedgerAccountNames {
    static func short(_ path: String) -> String {
        String(path.split(separator: ":").last ?? "")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: #"([\p{Ll}\p{N}])(\p{Lu})"#, with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: #"(\p{Lu})(\p{Lu}\p{Ll})"#, with: "$1 $2", options: .regularExpression)
            .split(separator: " ").map { word in
                let lower = word.lowercased()
                return lower == "and" || lower == "or" ? lower : String(word)
            }.joined(separator: " ")
    }

    static func breadcrumb(_ path: String) -> String {
        path.split(separator: ":").map { short(String($0)) }.joined(separator: " › ")
    }
}

struct LedgerChartPoint: Identifiable, Sendable {
    var date: Date
    var income = LedgerTotals()
    var expenses = LedgerTotals()
    var netWorth = LedgerTotals()

    var id: Date { date }
}

struct LedgerJournalRow: Identifiable, Sendable {
    var transaction: LedgerTransaction
    var summary: LedgerAmount?
    var scopedTotals: LedgerTotals? = nil
    var id: String { transaction.id }
}

struct LedgerJournalDay: Identifiable, Sendable {
    var date: Date
    var rows: [LedgerJournalRow]
    var assertions: [LedgerBalanceAssertion] = []
    var id: Date { date }
}

struct LedgerMarketComparison: Sendable {
    var basis: LedgerGainBasis
    var unrealized = LedgerTotals()
    var realized = LedgerTotals()
    var issue: String?
}

struct LedgerReport: Sendable {
    var sections: [LedgerCategory: LedgerAccountRow] = [:]
    var chartCadence = LedgerChartCadence.daily
    var points: [LedgerChartPoint] = []
    var journal: [LedgerJournalDay] = []
    var preferredCurrency = "CAD"
    var format = LedgerFormat.standard
    var defaultCollapsed: Set<String> = []
    var comparison: LedgerMarketComparison?

    var netIncome: LedgerTotals {
        var result = sections[.income]?.totals ?? LedgerTotals()
        if let expenses = sections[.expenses]?.totals { result.add(expenses, factor: -1) }
        return result
    }

    var netWorth: LedgerTotals { points.last?.netWorth ?? LedgerTotals() }

    func account(at path: String) -> LedgerAccountRow? {
        func find(in row: LedgerAccountRow) -> LedgerAccountRow? {
            if row.path == path { return row }
            guard LedgerDocument.contains(path, in: row.path) else { return nil }
            for child in row.children {
                if let match = find(in: child) { return match }
            }
            return nil
        }
        for section in sections.values {
            if let match = find(in: section) { return match }
        }
        return nil
    }

    func currencies(balance: Bool, target: String?) -> [String] {
        var codes = Set<String>()
        for category in (balance ? [.assets, .liabilities, .equity] : [.income, .expenses]) as [LedgerCategory] {
            if let section = sections[category] { codes.formUnion(section.totals.values.keys) }
        }
        for point in points {
            if balance { codes.formUnion(point.netWorth.values.keys) }
            else {
                codes.formUnion(point.income.values.keys)
                codes.formUnion(point.expenses.values.keys)
            }
        }
        if let target { codes.insert(target) }
        if codes.isEmpty { codes.insert(preferredCurrency) }
        return codes.sorted { LedgerFormat.compareCurrencies($0, $1, preferred: preferredCurrency) }
    }
}

enum LedgerReports {
    private struct Holding: Hashable {
        let currency: String
        let cost: LedgerLotCost?

        init(_ position: LedgerPosition) {
            currency = position.units.currency
            cost = position.cost
        }
    }

    private typealias Inventory = [Holding: Decimal]

    /// Builds the full, unbounded double-entry journal (all transactions and balance assertions).
    static func journal(document: LedgerDocument) -> [LedgerJournalDay] {
        var days: [LedgerJournalDay] = []
        for (index, tx) in document.transactions.enumerated() {
            if index % 256 == 0 && Task.isCancelled { return days }
            if days.last?.date != tx.date { days.append(.init(date: tx.date, rows: [])) }
            days[days.count - 1].rows.append(.init(transaction: tx, summary: nil, scopedTotals: nil))
        }
        if !document.balanceAssertions.isEmpty {
            days = mergeAssertions(document.balanceAssertions, into: days)
        }
        days.reverse()
        for i in days.indices { days[i].rows.reverse() }
        return days
    }

    static func make(document: LedgerDocument, period: LedgerPeriod, mode: LedgerValueMode, filter: String?,
                     gainBasis: LedgerGainBasis = .lots, acbRoots: Set<String> = [], chartCadence: LedgerChartCadence? = nil,
                     includeChart: Bool = true) -> LedgerReport {
        var prices = LedgerPriceBook(prices: mode == .cost || mode == .units ? [] : document.prices, operating: document.operatingCurrencies)
        let cadence = chartCadence ?? .inferred(for: period)
        var report = LedgerReport(chartCadence: cadence, preferredCurrency: mode.currency ?? document.operatingCurrencies.first ?? "CAD",
                                  format: document.presentation.format)
        let ends: [Date]
        if includeChart {
            let start = period.start ?? document.transactions.first?.date ?? period.end
            ends = cadence.bucketEnds(from: start, through: period.end)
            report.points = ends.map { LedgerChartPoint(date: $0) }
        } else {
            ends = [period.end]
        }

        var accounts: [String: LedgerTotals] = [:]
        var holdings: [String: Inventory] = [:]
        var acrossBalanceSheet: Inventory = [:]
        var realized = LedgerTotals()
        let categories = document.accounts.keys.reduce(into: [String: LedgerCategory]()) { $0[$1] = document.category(of: $1) }
        var index = 0
        for (bucket, end) in ends.enumerated() {
            if Task.isCancelled { return report }
            while index < document.transactions.count, document.transactions[index].date <= end {
                if index % 256 == 0 && Task.isCancelled { return report }
                let tx = document.transactions[index]
                index += 1
                let inPeriod = period.includes(tx.date)
                var journalValue = LedgerTotals()
                var matching = 0
                for post in tx.postings {
                    let category = categories[post.account] ?? document.category(of: post.account)
                    let isFlow = category == .income || category == .expenses
                    if !isFlow, category != nil {
                        for position in post.positions {
                            let holding = Holding(position)
                            holdings[post.account, default: [:]][holding, default: 0] += position.units.number
                            if includeChart && category != .equity { acrossBalanceSheet[holding, default: 0] += position.units.number }
                        }
                    }
                    guard inPeriod else { continue }
                    if isFlow, let category {
                        let value = positionsValue(post.positions, date: tx.date, mode: mode, prices: &prices)
                        accounts[post.account, default: .init()].add(value, factor: category.displaySign)
                        if includeChart {
                            if category == .income { report.points[bucket].income.add(value) }
                            else { report.points[bucket].expenses.add(value) }
                        }
                    }
                    if mode == .market && gainBasis == .lots && post.reducesLot, let quote = post.unitPrice {
                        realized.add(bookedGain(post.positions, at: quote, prices: &prices))
                    }
                    if let filter, LedgerDocument.contains(post.account, in: filter) {
                        matching += 1
                        journalValue.add(positionsValue(post.positions, date: tx.date, mode: mode, prices: &prices))
                    }
                }
                if inPeriod && (filter == nil || matching > 0) {
                    // Filtered registers summarize only the postings matching the viewed account,
                    // keeping natural Beancount posting signs while retaining the full transaction.
                    let amounts = filter == nil ? [] : journalValue.amounts(preferred: nil)
                    let summary = amounts.count == 1 ? amounts.first : nil
                    let scopedTotals = filter == nil ? nil : journalValue
                    if report.journal.last?.date != tx.date { report.journal.append(.init(date: tx.date, rows: [])) }
                    report.journal[report.journal.count - 1].rows.append(.init(transaction: tx, summary: summary, scopedTotals: scopedTotals))
                }
            }
            if includeChart {
                report.points[bucket].netWorth = inventoryValue(acrossBalanceSheet, date: end, mode: mode, prices: &prices)
            }
        }
        let matchingAssertions = document.balanceAssertions.filter { assertion in
            period.includes(assertion.date) && (filter.map { LedgerDocument.contains(assertion.account, in: $0) } ?? true)
        }
        if !matchingAssertions.isEmpty {
            report.journal = mergeAssertions(matchingAssertions, into: report.journal)
        }
        report.journal.reverse()
        for i in report.journal.indices { report.journal[i].rows.reverse() }

        var gains: [String: LedgerTotals] = [:]
        if mode == .market {
            if gainBasis == .acb {
                let roots = acbRoots.isEmpty ? document.acb.accountRoots : acbRoots
                let acb = LedgerACB.analyze(document, period: period, roots: roots, prices: &prices)
                gains = acb.gains(on: period.end, prices: &prices)
                report.comparison = .init(basis: .acb, realized: acb.issue == nil ? acb.realized : .init(), issue: acb.issue)
            } else {
                for (account, inventory) in holdings where categories[account] == .assets || categories[account] == .liabilities {
                    var net = LedgerTotals()
                    for (holding, number) in inventory where number != 0 {
                        if let cost = holding.cost, let quote = prices.marketRate(holding.currency, preferred: cost.rate.currency, on: period.end),
                           let rate = prices.rate(cost.rate.currency, quote.currency, on: cost.date) {
                            net.add(.init(number: number * (quote.number - cost.rate.number * rate), currency: quote.currency), keepZero: true)
                        }
                    }
                    if !net.values.isEmpty { gains[account] = net }
                }
                report.comparison = .init(basis: .lots, realized: realized)
            }
            for gain in gains.values { report.comparison?.unrealized.add(gain) }
        }

        for (account, inventory) in holdings {
            accounts[account] = inventoryValue(inventory, date: period.end, mode: mode, prices: &prices)
                .signed(categories[account]?.displaySign ?? 1)
        }

        var subtotals: [String: LedgerTotals] = [:]
        var subgains: [String: LedgerTotals] = [:]
        var childPaths: [String: Set<String>] = [:]
        var directPaths: Set<String> = []
        let activePaths = Set(accounts.keys).union(gains.keys)
        for account in activePaths {
            let total = accounts[account, default: .init()]
            let gain = gains[account, default: .init()]
            guard !total.values.isEmpty || !gain.values.isEmpty else { continue }
            directPaths.insert(account)
            var lineage = ""
            for component in account.split(separator: ":") {
                let next = lineage.isEmpty ? String(component) : lineage + ":" + component
                childPaths[lineage, default: []].insert(next)
                subtotals[next, default: .init()].add(total)
                subgains[next, default: .init()].add(gain)
                lineage = next
            }
        }
        func node(_ path: String) -> LedgerAccountRow {
            let children = (childPaths[path] ?? []).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending ||
                ($0.localizedCaseInsensitiveCompare($1) == .orderedSame && $0 < $1) }.map(node)
            let totals = subtotals[path, default: .init()]
            let gains = subgains[path, default: .init()]
            let currencies = children.reduce(into: Set(totals.values.keys)) { $0.formUnion($1.currencies) }
            return .init(path: path, totals: totals, gains: gains, children: children, currencies: currencies,
                         hasDirectActivity: directPaths.contains(path))
        }
        for category in LedgerCategory.allCases { report.sections[category] = node(document.root(for: category)) }
        report.defaultCollapsed = document.presentation.collapsed(in: Set(childPaths.keys))
        return report
    }

    private static func mergeAssertions(_ assertions: [LedgerBalanceAssertion], into days: [LedgerJournalDay]) -> [LedgerJournalDay] {
        var merged: [LedgerJournalDay] = []
        merged.reserveCapacity(days.count + assertions.count)
        var dayIndex = 0
        var assertionIndex = 0
        while dayIndex < days.count || assertionIndex < assertions.count {
            if dayIndex < days.count && (assertionIndex >= assertions.count || days[dayIndex].date < assertions[assertionIndex].date) {
                merged.append(days[dayIndex])
                dayIndex += 1
            } else if assertionIndex < assertions.count && (dayIndex >= days.count || assertions[assertionIndex].date < days[dayIndex].date) {
                let date = assertions[assertionIndex].date
                var group: [LedgerBalanceAssertion] = []
                while assertionIndex < assertions.count && assertions[assertionIndex].date == date {
                    group.append(assertions[assertionIndex])
                    assertionIndex += 1
                }
                merged.append(.init(date: date, rows: [], assertions: group))
            } else {
                var day = days[dayIndex]
                let date = day.date
                while assertionIndex < assertions.count && assertions[assertionIndex].date == date {
                    day.assertions.append(assertions[assertionIndex])
                    assertionIndex += 1
                }
                merged.append(day)
                dayIndex += 1
            }
        }
        return merged
    }

    private static func positionsValue(_ positions: [LedgerPosition], date: Date, mode: LedgerValueMode, prices: inout LedgerPriceBook) -> LedgerTotals {
        positions.reduce(into: LedgerTotals()) { total, position in
            let value = value(Holding(position), position.units.number, date: date, mode: mode, prices: &prices)
            total.add(value, keepZero: value.number == 0 && position.units.number != 0)
        }
    }

    private static func inventoryValue(_ inventory: Inventory, date: Date, mode: LedgerValueMode, prices: inout LedgerPriceBook) -> LedgerTotals {
        var total = LedgerTotals()
        for (holding, units) in inventory where units != 0 {
            let value = value(holding, units, date: date, mode: mode, prices: &prices)
            total.add(value, keepZero: value.number == 0)
        }
        return total
    }

    private static func value(_ holding: Holding, _ qty: Decimal, date: Date, mode: LedgerValueMode, prices: inout LedgerPriceBook) -> LedgerAmount {
        let code = holding.currency
        let units = LedgerAmount(number: qty, currency: code)
        if mode == .units { return units }
        let cost = holding.cost.map { LedgerAmount(number: qty * $0.rate.number, currency: $0.rate.currency) }
        if mode == .cost { return cost ?? units }
        if let destination = mode.currency, let rate = prices.rate(code, destination, on: date) {
            return .init(number: qty * rate, currency: destination)
        }
        let uncostedCash = holding.cost == nil && prices.isMoney(code)
        let quote = uncostedCash ? nil : prices.marketRate(code, preferred: holding.cost?.rate.currency, on: date)
        let base = quote.map { LedgerAmount(number: qty * $0.number, currency: $0.currency) } ?? cost ?? units
        if let destination = mode.currency, let rate = prices.rate(base.currency, destination, on: date) {
            return .init(number: base.number * rate, currency: destination)
        }
        return base
    }

    private static func bookedGain(_ positions: [LedgerPosition], at quote: LedgerAmount, prices: inout LedgerPriceBook) -> LedgerTotals {
        var total = LedgerTotals()
        for position in positions {
            guard let cost = position.cost,
                  let rate = prices.rate(cost.rate.currency, quote.currency, on: cost.date) else { continue }
            total.add(.init(number: -position.units.number * (quote.number - cost.rate.number * rate), currency: quote.currency), keepZero: true)
        }
        return total
    }
}
