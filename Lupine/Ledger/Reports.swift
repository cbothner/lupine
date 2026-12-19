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

    private struct CostedKey: Hashable {
        let currency: String
        let costCurrency: String?
    }

    private struct CostedAggregate {
        var units = FastDecimalSum()
        var costBasis = FastDecimalSum()
        var hasZeroCostLot = false
    }

    private typealias Inventory = [Holding: Decimal]

    /// Inline single-currency fast accumulator (zero dictionary hashing for 95%+ of accounts/totals).
    private struct FastCurrencyTotals {
        var c0 = ""
        var s0 = FastDecimalSum()
        var z0 = false
        var has0 = false
        var extra: [String: (sum: FastDecimalSum, keepZero: Bool)]? = nil

        @inline(__always)
        var isEmpty: Bool { !has0 }

        @inline(__always)
        mutating func add(_ currency: String, _ number: Decimal, negate: Bool = false, keepZero: Bool = false) {
            if !has0 {
                c0 = currency
                if negate { s0.addNegated(number) } else { s0.add(number) }
                z0 = keepZero
                has0 = true
                return
            }
            if currency == c0 {
                if negate { s0.addNegated(number) } else { s0.add(number) }
                z0 = (number == 0) ? (z0 || keepZero) : keepZero
                return
            }
            var entry = extra?[currency] ?? (FastDecimalSum(), false)
            if negate { entry.sum.addNegated(number) } else { entry.sum.add(number) }
            entry.keepZero = (number == 0) ? (entry.keepZero || keepZero) : keepZero
            if extra == nil { extra = [currency: entry] } else { extra![currency] = entry }
        }

        @inline(__always)
        mutating func addTotals(_ totals: LedgerTotals, negate: Bool = false) {
            for (cur, num) in totals.values {
                add(cur, num, negate: negate, keepZero: num == 0)
            }
        }

        @inline(__always)
        func forEachNonZero(_ body: (String, Decimal) -> Void) {
            if has0 {
                let v = s0.decimalValue
                if v != 0 { body(c0, v) }
            }
            if let extra {
                for (cur, entry) in extra {
                    let v = entry.sum.decimalValue
                    if v != 0 { body(cur, v) }
                }
            }
        }

        func toLedgerTotals() -> LedgerTotals {
            var result = LedgerTotals()
            if has0 {
                let v = s0.decimalValue
                if v != 0 || z0 { result.add(.init(number: v, currency: c0), keepZero: z0) }
            }
            if let extra {
                for (cur, entry) in extra {
                    let v = entry.sum.decimalValue
                    if v != 0 || entry.keepZero { result.add(.init(number: v, currency: cur), keepZero: entry.keepZero) }
                }
            }
            return result
        }
    }

    /// Builds the full, unbounded double-entry journal (all transactions and balance assertions).
    static func journal(document: LedgerDocument) -> [LedgerJournalDay] {
        var days: [LedgerJournalDay] = []
        days.reserveCapacity(min(document.transactions.count, 4096))
        for (index, tx) in document.transactions.enumerated() {
            if index & 255 == 0 && Task.isCancelled { return days }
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
                     includeChart: Bool = true, includeJournal: Bool = true) -> LedgerReport {
        var prices = (mode == .cost || mode == .units)
            ? LedgerPriceBook(prices: [], operating: document.operatingCurrencies)
            : LedgerPriceBook(document: document)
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

        // Pre-index accounts to dense integer IDs so the hot transaction loop uses flat array indexing
        // instead of repeated String hashing and prefix-matching on every posting.
        let trackIndividualLots = (mode == .market && gainBasis == .lots)
        var accountIndex: [String: Int] = [:]
        accountIndex.reserveCapacity(document.accounts.count + 8)
        var accountNames: [String] = []
        accountNames.reserveCapacity(document.accounts.count + 8)
        var accountCategories: [LedgerCategory?] = []
        accountCategories.reserveCapacity(document.accounts.count + 8)
        var accountMatchesFilter: [Bool] = []
        accountMatchesFilter.reserveCapacity(document.accounts.count + 8)
        var accountFlowTotals: [FastCurrencyTotals] = []
        accountFlowTotals.reserveCapacity(document.accounts.count + 8)
        var accountUncosted: [FastCurrencyTotals] = []
        accountUncosted.reserveCapacity(document.accounts.count + 8)
        var accountCostedAgg: [[CostedKey: CostedAggregate]] = []
        accountCostedAgg.reserveCapacity(document.accounts.count + 8)
        var accountCostedLots: [[Holding: Decimal]] = []
        if trackIndividualLots { accountCostedLots.reserveCapacity(document.accounts.count + 8) }

        @inline(__always)
        func resolveAccount(_ name: String) -> Int {
            if let existing = accountIndex[name] { return existing }
            let id = accountNames.count
            accountIndex[name] = id
            accountNames.append(name)
            accountCategories.append(document.category(of: name))
            accountMatchesFilter.append(filter.map { LedgerDocument.contains(name, in: $0) } ?? false)
            accountFlowTotals.append(FastCurrencyTotals())
            accountUncosted.append(FastCurrencyTotals())
            accountCostedAgg.append([:])
            if trackIndividualLots { accountCostedLots.append([:]) }
            return id
        }

        for name in document.accounts.keys {
            _ = resolveAccount(name)
        }

        var acrossUncosted = FastCurrencyTotals()
        var acrossCostedAgg: [CostedKey: CostedAggregate] = [:]
        var acrossCostedTotals = FastCurrencyTotals()
        var hasZeroCostRate = false
        var realized = LedgerTotals()
        let isSimpleCost = (mode == .cost)
        let isSimpleUnits = (mode == .units)
        let hasFilter = (filter != nil)
        let periodStart = period.start ?? .distantPast
        let periodEnd = period.end
        let incomePrefix = document.root(for: .income) + ":"
        let expensesPrefix = document.root(for: .expenses) + ":"
        var lastAcctName = ""
        var lastAcctID = -1

        var index = 0
        let txCount = document.transactions.count
        document.transactions.withUnsafeBufferPointer { txBuf in
            for (bucket, end) in ends.enumerated() {
                if Task.isCancelled { return }
                var bucketIncome = FastCurrencyTotals()
                var bucketExpenses = FastCurrencyTotals()
                while index < txCount, txBuf[index].date <= end {
                    if index & 255 == 0 && Task.isCancelled { return }
                    let txDate = txBuf[index].date
                    let inPeriod = txDate >= periodStart && txDate <= periodEnd
                    var journalValue = FastCurrencyTotals()
                    var matching = 0

                    txBuf[index].postings.withUnsafeBufferPointer { posts in
                        for p in 0 ..< posts.count {
                            let acctName = posts[p].account
                            if !inPeriod && (acctName.hasPrefix(expensesPrefix) || acctName.hasPrefix(incomePrefix)) {
                                continue
                            }
                            let acctID: Int
                            if acctName == lastAcctName && lastAcctID >= 0 {
                                acctID = lastAcctID
                            } else {
                                acctID = resolveAccount(acctName)
                                lastAcctName = acctName
                                lastAcctID = acctID
                            }
                            let category = accountCategories[acctID]
                            let isFlow = (category == .income || category == .expenses)

                            if !isFlow {
                                if let category {
                                    let includeInNetWorth = includeChart && category != .equity
                                    if posts[p].cost == nil {
                                        if let units = posts[p].units {
                                            accountUncosted[acctID].add(units.currency, units.number)
                                            if includeInNetWorth {
                                                acrossUncosted.add(units.currency, units.number)
                                            }
                                        }
                                    } else {
                                        for position in posts[p].costedPositions {
                                            let key = CostedKey(currency: position.units.currency, costCurrency: position.cost?.rate.currency)
                                            let costDelta = position.cost.map { position.units.number * $0.rate.number }
                                            let isZeroCost = (position.cost?.rate.number == 0)

                                            var acctAgg = accountCostedAgg[acctID][key] ?? CostedAggregate()
                                            acctAgg.units.add(position.units.number)
                                            if let costDelta { acctAgg.costBasis.add(costDelta) }
                                            if isZeroCost { acctAgg.hasZeroCostLot = true }
                                            accountCostedAgg[acctID][key] = acctAgg

                                            if trackIndividualLots && (category == .assets || category == .liabilities) {
                                                accountCostedLots[acctID][Holding(position), default: 0] += position.units.number
                                            }

                                            if includeInNetWorth {
                                                if isSimpleCost {
                                                    if let cost = position.cost {
                                                        if cost.rate.number == 0 { hasZeroCostRate = true }
                                                        acrossCostedTotals.add(cost.rate.currency, costDelta!)
                                                    } else {
                                                        acrossCostedTotals.add(position.units.currency, position.units.number)
                                                    }
                                                }
                                                var agg = acrossCostedAgg[key] ?? CostedAggregate()
                                                agg.units.add(position.units.number)
                                                if let costDelta { agg.costBasis.add(costDelta) }
                                                if isZeroCost { agg.hasZeroCostLot = true }
                                                acrossCostedAgg[key] = agg
                                            }
                                        }
                                    }
                                }
                            }

                            if !inPeriod { continue }

                            if isFlow, let category {
                                let negate = (category == .income)
                                if posts[p].cost == nil {
                                    if let units = posts[p].units {
                                        let amt = uncostedValue(units.currency, units.number, date: txDate, mode: mode, prices: &prices)
                                        let keepZ = amt.number == 0 && units.number != 0
                                        accountFlowTotals[acctID].add(amt.currency, amt.number, negate: negate, keepZero: keepZ)
                                        if includeChart {
                                            if negate { bucketIncome.add(amt.currency, amt.number, keepZero: keepZ) }
                                            else { bucketExpenses.add(amt.currency, amt.number, keepZero: keepZ) }
                                        }
                                    }
                                } else {
                                    let val = positionsValue(posts[p].costedPositions, date: txDate, mode: mode, prices: &prices)
                                    accountFlowTotals[acctID].addTotals(val, negate: negate)
                                    if includeChart {
                                        if negate { bucketIncome.addTotals(val) }
                                        else { bucketExpenses.addTotals(val) }
                                    }
                                }
                            }

                            if trackIndividualLots && posts[p].reducesLot, let quote = posts[p].unitPrice {
                                realized.add(bookedGain(posts[p].costedPositions, at: quote, prices: &prices))
                            }

                            if includeJournal && hasFilter && accountMatchesFilter[acctID] {
                                matching += 1
                                if posts[p].cost == nil {
                                    if let units = posts[p].units {
                                        let amt = uncostedValue(units.currency, units.number, date: txDate, mode: mode, prices: &prices)
                                        journalValue.add(amt.currency, amt.number, keepZero: amt.number == 0 && units.number != 0)
                                    }
                                } else {
                                    journalValue.addTotals(positionsValue(posts[p].costedPositions, date: txDate, mode: mode, prices: &prices))
                                }
                            }
                        }
                    }

                    if includeJournal && inPeriod && (!hasFilter || matching > 0) {
                        // Filtered registers summarize only the postings matching the viewed account,
                        // keeping natural Beancount posting signs while retaining the full transaction.
                        let summary: LedgerAmount?
                        let scopedTotals: LedgerTotals?
                        if hasFilter {
                            let totals = journalValue.toLedgerTotals()
                            scopedTotals = totals
                            if totals.values.count == 1, let only = totals.values.first {
                                summary = .init(number: only.value, currency: only.key)
                            } else {
                                summary = nil
                            }
                        } else {
                            summary = nil
                            scopedTotals = nil
                        }
                        if report.journal.last?.date != txDate { report.journal.append(.init(date: txDate, rows: [])) }
                        report.journal[report.journal.count - 1].rows.append(.init(transaction: txBuf[index], summary: summary, scopedTotals: scopedTotals))
                    }
                    index += 1
                }
                if includeChart {
                    if !bucketIncome.isEmpty { report.points[bucket].income = bucketIncome.toLedgerTotals() }
                    if !bucketExpenses.isEmpty { report.points[bucket].expenses = bucketExpenses.toLedgerTotals() }
                    if isSimpleCost && !hasZeroCostRate {
                        var total = acrossUncosted.toLedgerTotals()
                        if !acrossCostedTotals.isEmpty {
                            total.add(acrossCostedTotals.toLedgerTotals())
                        }
                        report.points[bucket].netWorth = total
                    } else if isSimpleUnits {
                        var total = acrossUncosted.toLedgerTotals()
                        for (key, agg) in acrossCostedAgg {
                            let qty = agg.units.decimalValue
                            if qty != 0 { total.add(.init(number: qty, currency: key.currency)) }
                        }
                        report.points[bucket].netWorth = total
                    } else {
                        report.points[bucket].netWorth = aggregatedInventoryValue(
                            uncosted: acrossUncosted,
                            costed: acrossCostedAgg,
                            date: end,
                            mode: mode,
                            prices: &prices
                        )
                    }
                }
            }
        }
        if Task.isCancelled { return report }

        if includeJournal {
            let matchingAssertions = document.balanceAssertions.filter { assertion in
                period.includes(assertion.date) && (filter.map { LedgerDocument.contains(assertion.account, in: $0) } ?? true)
            }
            if !matchingAssertions.isEmpty {
                report.journal = mergeAssertions(matchingAssertions, into: report.journal)
            }
            report.journal.reverse()
            for i in report.journal.indices { report.journal[i].rows.reverse() }
        }

        var gains: [String: LedgerTotals] = [:]
        if mode == .market {
            if gainBasis == .acb {
                let roots = acbRoots.isEmpty ? document.acb.accountRoots : acbRoots
                let acb = LedgerACB.analyze(document, period: period, roots: roots, prices: &prices)
                gains = acb.gains(on: period.end, prices: &prices)
                report.comparison = .init(basis: .acb, realized: acb.issue == nil ? acb.realized : .init(), issue: acb.issue)
            } else {
                for acctID in accountNames.indices {
                    let cat = accountCategories[acctID]
                    guard (cat == .assets || cat == .liabilities), !accountCostedLots[acctID].isEmpty else { continue }
                    var net = LedgerTotals()
                    for (holding, number) in accountCostedLots[acctID] where number != 0 {
                        if let cost = holding.cost,
                           let quote = prices.marketRate(holding.currency, preferred: cost.rate.currency, on: period.end),
                           let rate = prices.rate(cost.rate.currency, quote.currency, on: cost.date) {
                            net.add(.init(number: number * (quote.number - cost.rate.number * rate), currency: quote.currency), keepZero: true)
                        }
                    }
                    if !net.values.isEmpty { gains[accountNames[acctID]] = net }
                }
                report.comparison = .init(basis: .lots, realized: realized)
            }
            for gain in gains.values { report.comparison?.unrealized.add(gain) }
        }

        var accounts: [String: LedgerTotals] = [:]
        accounts.reserveCapacity(accountNames.count)
        for acctID in accountNames.indices {
            let name = accountNames[acctID]
            let cat = accountCategories[acctID]
            let isFlow = (cat == .income || cat == .expenses)
            if isFlow {
                if !accountFlowTotals[acctID].isEmpty {
                    let totals = accountFlowTotals[acctID].toLedgerTotals()
                    if !totals.values.isEmpty { accounts[name] = totals }
                }
            } else if !accountUncosted[acctID].isEmpty || !accountCostedAgg[acctID].isEmpty {
                let valued = aggregatedInventoryValue(
                    uncosted: accountUncosted[acctID],
                    costed: accountCostedAgg[acctID],
                    date: period.end,
                    mode: mode,
                    prices: &prices
                )
                if !valued.values.isEmpty {
                    accounts[name] = valued.signed(cat?.displaySign ?? 1)
                }
            }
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

    private static func aggregatedInventoryValue(
        uncosted: FastCurrencyTotals,
        costed: [CostedKey: CostedAggregate],
        date: Date,
        mode: LedgerValueMode,
        prices: inout LedgerPriceBook
    ) -> LedgerTotals {
        var total = LedgerTotals()
        uncosted.forEachNonZero { code, units in
            let amt = uncostedValue(code, units, date: date, mode: mode, prices: &prices)
            total.add(amt, keepZero: amt.number == 0)
        }
        for (key, agg) in costed {
            let qty = agg.units.decimalValue
            let code = key.currency
            if mode == .units {
                if qty != 0 { total.add(.init(number: qty, currency: code)) }
                continue
            }
            if mode == .cost {
                if let costCur = key.costCurrency {
                    let basis = agg.costBasis.decimalValue
                    if basis != 0 || (agg.hasZeroCostLot && qty != 0) {
                        total.add(.init(number: basis, currency: costCur), keepZero: basis == 0)
                    }
                } else if qty != 0 {
                    total.add(.init(number: qty, currency: code))
                }
                continue
            }
            if let destination = mode.currency, let rate = prices.rate(code, destination, on: date) {
                if qty != 0 {
                    let amt = LedgerAmount(number: qty * rate, currency: destination)
                    total.add(amt, keepZero: amt.number == 0)
                }
                continue
            }
            let uncostedCash = key.costCurrency == nil && prices.isMoney(code)
            let quote = uncostedCash ? nil : prices.marketRate(code, preferred: key.costCurrency, on: date)
            let base: LedgerAmount
            if let quote {
                guard qty != 0 else { continue }
                base = LedgerAmount(number: qty * quote.number, currency: quote.currency)
            } else if let costCur = key.costCurrency {
                let basis = agg.costBasis.decimalValue
                guard basis != 0 || (agg.hasZeroCostLot && qty != 0) else { continue }
                base = LedgerAmount(number: basis, currency: costCur)
            } else {
                guard qty != 0 else { continue }
                base = LedgerAmount(number: qty, currency: code)
            }
            let finalAmt: LedgerAmount
            if let destination = mode.currency, let rate = prices.rate(base.currency, destination, on: date) {
                finalAmt = LedgerAmount(number: base.number * rate, currency: destination)
            } else {
                finalAmt = base
            }
            total.add(finalAmt, keepZero: finalAmt.number == 0)
        }
        return total
    }

    @inline(__always)
    private static func uncostedValue(_ code: String, _ qty: Decimal, date: Date, mode: LedgerValueMode,
                                      prices: inout LedgerPriceBook) -> LedgerAmount {
        let units = LedgerAmount(number: qty, currency: code)
        if mode == .units || mode == .cost { return units }
        if let destination = mode.currency, let rate = prices.rate(code, destination, on: date) {
            return .init(number: qty * rate, currency: destination)
        }
        let quote = prices.isMoney(code) ? nil : prices.marketRate(code, preferred: nil, on: date)
        let base = quote.map { LedgerAmount(number: qty * $0.number, currency: $0.currency) } ?? units
        if let destination = mode.currency, let rate = prices.rate(base.currency, destination, on: date) {
            return .init(number: base.number * rate, currency: destination)
        }
        return base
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
