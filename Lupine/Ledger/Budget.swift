import Foundation

struct LedgerBudgetTransaction: Identifiable, Sendable {
    var transaction: LedgerTransaction
    var amount: LedgerTotals
    var id: String { transaction.id }
}

struct LedgerBudgetEnvelope: Identifiable, Sendable {
    var account: String
    var category: LedgerCategory?
    var carryover: LedgerTotals
    var allocated: LedgerTotals
    var activity: LedgerTotals
    var balance: LedgerTotals
    var isAuto: Bool
    var hasExplicitAllocation: Bool
    var explicitAllocation: LedgerAmount?
    var scheduledCount: Int
    var scheduledTotal: LedgerTotals
    var mappedAccounts: [String]
    var transactions: [LedgerBudgetTransaction]

    var id: String { account }

    var parentLabel: String? {
        let parts = account.split(separator: ":").dropFirst()
        guard parts.count >= 2 else { return nil }
        return parts.dropLast().map { LedgerAccountNames.short(String($0)) }.joined(separator: " › ")
    }

    var leafLabel: String {
        LedgerAccountNames.short(account)
    }

    var displayName: String {
        if let parentLabel { return "\(parentLabel) · \(leafLabel)" }
        return leafLabel
    }
}

struct LedgerBudgetSection: Identifiable, Sendable {
    var category: LedgerCategory?
    var title: String
    var envelopes: [LedgerBudgetEnvelope]
    var carryover: LedgerTotals
    var allocated: LedgerTotals
    var activity: LedgerTotals
    var balance: LedgerTotals

    var id: String { title }
}

struct LedgerBudgetMonth: Identifiable, Sendable {
    var month: LedgerYearMonth
    var income: LedgerTotals
    var priorUnallocated: LedgerTotals
    var allocated: LedgerTotals
    var toBeBudgeted: LedgerTotals
    var sections: [LedgerBudgetSection]
    var envelopes: [LedgerBudgetEnvelope]

    var id: LedgerYearMonth { month }

    func envelope(for account: String) -> LedgerBudgetEnvelope? {
        envelopes.first { $0.account == account }
    }
}

struct LedgerBudgetReport: Sendable {
    var isConfigured: Bool
    var months: [LedgerYearMonth]
    var currentMonth: LedgerYearMonth
    var primaryCurrency: String
    var operatingCurrencies: [String]
    var format: LedgerFormat
    var budgetFile: String?
    var monthsByKey: [LedgerYearMonth: LedgerBudgetMonth]
    var allEnvelopes: [String]
    var mappedAccounts: [String: Set<String>]
    var errors: [String]

    func month(_ ym: LedgerYearMonth) -> LedgerBudgetMonth? {
        monthsByKey[ym]
    }

    var defaultMonth: LedgerYearMonth? {
        if monthsByKey[currentMonth] != nil { return currentMonth }
        return months.last
    }
}

enum LedgerBudget {
    struct AnchorRegex {
        let pattern: String
        let regex: NSRegularExpression

        init?(_ pattern: String) {
            guard let regex = try? NSRegularExpression(pattern: "\\A(?:" + pattern + ")") else { return nil }
            self.pattern = pattern
            self.regex = regex
        }

        func matches(_ text: String) -> Bool {
            let range = NSRange(text.startIndex..., in: text)
            return regex.firstMatch(in: text, range: range) != nil
        }
    }

    static func exactAccount(fromPattern pattern: String) -> String? {
        guard pattern.hasPrefix("^"), pattern.hasSuffix("$"), pattern.count > 2 else { return nil }
        let body = String(pattern.dropFirst().dropLast())
        let meta: Set<Character> = [".", "*", "+", "?", "[", "]", "(", ")", "{", "}", "|", "^", "$", "\\"]
        guard !body.contains(where: { meta.contains($0) }), Beancount.validAccount(body) else { return nil }
        return body
    }

    static func targetFile(in document: LedgerDocument) -> String? {
        if let exact = document.files.first(where: { $0 == "budgets.beancount" }) { return exact }
        if let nested = document.files.first(where: { ($0 as NSString).lastPathComponent == "budgets.beancount" }) { return nested }
        if let existing = document.budget.files.first(where: { document.files.contains($0) }) { return existing }
        return document.files.first
    }

    static func build(document: LedgerDocument, today: Date, currencyOverride: String? = nil) -> LedgerBudgetReport {
        let settings = document.budget
        let currentMonth = LedgerYearMonth(today)
        let primaryFallback = document.operatingCurrencies.first ?? "USD"
        let operating: [String]
        if let currencyOverride {
            operating = [currencyOverride]
        } else if !settings.currencies.isEmpty {
            operating = settings.currencies
        } else if !document.operatingCurrencies.isEmpty {
            operating = document.operatingCurrencies
        } else {
            operating = [primaryFallback]
        }
        let primary = operating[0]

        guard settings.isConfigured else {
            return LedgerBudgetReport(
                isConfigured: false,
                months: [],
                currentMonth: currentMonth,
                primaryCurrency: primary,
                operatingCurrencies: operating,
                format: document.presentation.format,
                budgetFile: targetFile(in: document),
                monthsByKey: [:],
                allEnvelopes: [],
                mappedAccounts: [:],
                errors: []
            )
        }

        let startDate = settings.effectiveStartDate
        let monthsAhead = max(1, settings.monthsAhead ?? 0)
        let endDate = max(startDate, currentMonth.adding(months: monthsAhead))
        let months = LedgerYearMonth.months(from: startDate, through: endDate)
        let allowNegativeRollover = settings.allowNegativeRollover ?? false
        let includeStartingBalance = settings.includeStartingBalance ?? true

        let budgetRegexes = settings.budgetAccounts.compactMap(AnchorRegex.init)
        let ignoreRegexes = settings.ignoreAccounts.compactMap(AnchorRegex.init)
        let incomeRegexes = (settings.incomeAccounts.isEmpty ? ["^\(document.root(for: .income)):"] : settings.incomeAccounts)
            .compactMap(AnchorRegex.init)
        let mappingPairs: [(AnchorRegex, String)] = settings.mappings.compactMap { mapping in
            AnchorRegex(mapping.pattern).map { ($0, mapping.account) }
        }

        var prices = LedgerPriceBook(document: document, operating: operating)
        var errors: [String] = []

        // Per-month income & per-envelope state
        struct MonthIncome {
            var availIncome = LedgerTotals()
            var rolledOver = LedgerTotals()
            var budgeted = LedgerTotals() // negative sum of envelope budgeted (matches fava-envelope)
            var toBeBudgeted = LedgerTotals()
        }
        struct MonthEnvelope {
            var allocateFill = false
            var hasExplicitAllocation = false
            var explicitAllocation: LedgerAmount?
            var budgeted = LedgerTotals()
            var activity = LedgerTotals()
            var carryover = LedgerTotals()
            var available = LedgerTotals()
            var scheduledCount = 0
            var scheduledTotal = LedgerTotals()
            var transactions: [LedgerBudgetTransaction] = []

            var isEmpty: Bool {
                budgeted.values.isEmpty && activity.values.isEmpty && available.values.isEmpty
            }
        }

        var incomeByMonth: [LedgerYearMonth: MonthIncome] = [:]
        var envelopes: [String: [LedgerYearMonth: MonthEnvelope]] = [:]
        var mappedAccounts: [String: Set<String>] = [:]

        // 1. Starting balance of budget accounts strictly before startDate.firstDay
        let rangeStart = startDate.firstDay
        let rangeEnd = endDate.lastDay
        var startingBalance = LedgerTotals()

        // Raw activity balances before month-end conversion and sign flip
        var rawBalances: [String: [LedgerYearMonth: LedgerTotals]] = [:]
        var rawScheduled: [String: [LedgerYearMonth: (count: Int, totals: LedgerTotals)]] = [:]
        var txByEnvelopeMonth: [String: [LedgerYearMonth: [(tx: LedgerTransaction, raw: LedgerTotals)]]] = [:]

        // Cache per-account regex classification so each unique account is matched once instead of per posting.
        struct AccountClassification {
            let isBudget: Bool
            let mappedTarget: String
            let finalAccount: String? // nil means skip (on-budget leg)
        }
        var accountClassCache: [String: AccountClassification] = [:]
        accountClassCache.reserveCapacity(document.accounts.count + 8)

        @inline(__always)
        func classify(_ account: String) -> AccountClassification {
            if let cached = accountClassCache[account] { return cached }
            let isBudget = matchesAny(account, budgetRegexes)
            var target = account
            for (regex, dest) in mappingPairs where regex.matches(target) {
                target = dest
                break
            }
            let finalAccount: String?
            if matchesAny(target, ignoreRegexes) || matchesAny(target, incomeRegexes) {
                finalAccount = "Income"
            } else if isBudget {
                finalAccount = nil
            } else {
                finalAccount = target
            }
            let info = AccountClassification(isBudget: isBudget, mappedTarget: target, finalAccount: finalAccount)
            accountClassCache[account] = info
            return info
        }

        for tx in document.transactions {
            if tx.date < rangeStart {
                if includeStartingBalance {
                    for posting in tx.postings where classify(posting.account).isBudget {
                        posting.forEachPosition { position in
                            startingBalance.add(position.units)
                        }
                    }
                }
                continue
            }
            if tx.date > rangeEnd { break }

            let containsBudgetAccount = tx.postings.contains { classify($0.account).isBudget }
            guard containsBudgetAccount else { continue }

            let month = LedgerYearMonth(tx.date)
            var txEnvelopeRaw: [String: LedgerTotals] = [:]
            var txEnvelopeOrder: [String] = []

            for posting in tx.postings {
                let info = classify(posting.account)
                mappedAccounts[info.mappedTarget, default: []].insert(posting.account)

                guard let finalAccount = info.finalAccount else { continue }

                // Inline FX price conversion when posting currency is not in operating currencies
                // and posting has an explicit @ / @@ price in an operating currency.
                let inlineFX: LedgerAmount?
                if let units = posting.units,
                   !operating.contains(units.currency),
                   let price = posting.price,
                   operating.contains(price.currency) {
                    let convertedNumber: Decimal = posting.totalPrice
                        ? (units.number < 0 ? -price.number : price.number)
                        : (units.number * price.number)
                    inlineFX = .init(number: convertedNumber, currency: primary)
                } else {
                    inlineFX = nil
                }

                @inline(__always)
                func forEachAmount(_ body: (LedgerAmount) -> Void) {
                    if let inlineFX {
                        body(inlineFX)
                    } else {
                        posting.forEachPosition { body($0.units) }
                    }
                }

                if tx.flag == "X" && finalAccount != "Income" {
                    var entry = rawScheduled[finalAccount, default: [:]][month] ?? (0, LedgerTotals())
                    entry.count += 1
                    forEachAmount { entry.totals.add($0) }
                    rawScheduled[finalAccount, default: [:]][month] = entry
                }

                if finalAccount != "Income" {
                    if txEnvelopeRaw[finalAccount] == nil {
                        txEnvelopeOrder.append(finalAccount)
                        txEnvelopeRaw[finalAccount] = LedgerTotals()
                    }
                    forEachAmount { txEnvelopeRaw[finalAccount]?.add($0) }
                }

                forEachAmount { rawBalances[finalAccount, default: [:]][month, default: .init()].add($0) }
            }

            for envAccount in txEnvelopeOrder {
                if let raw = txEnvelopeRaw[envAccount] {
                    txByEnvelopeMonth[envAccount, default: [:]][month, default: []].append((tx, raw))
                }
            }
        }

        // Convert monthly activity to operating currencies as of month.lastDay and sign-flip
        for (account, monthMap) in rawBalances {
            for (month, balance) in monthMap {
                let converted = convertToOperating(balance, date: month.lastDay, operating: operating, prices: &prices)
                let flipped = converted.signed(-1)
                if account == "Income" {
                    incomeByMonth[month, default: .init()].availIncome = flipped
                } else {
                    envelopes[account, default: [:]][month, default: .init()].activity = flipped
                }
            }
        }

        for (account, monthMap) in rawScheduled {
            for (month, info) in monthMap {
                let converted = convertToPrimary(info.totals, date: month.lastDay, primary: primary, prices: &prices)
                envelopes[account, default: [:]][month, default: .init()].scheduledCount = info.count
                envelopes[account, default: [:]][month, default: .init()].scheduledTotal = converted.signed(-1)
            }
        }

        for (account, monthMap) in txByEnvelopeMonth {
            for (month, items) in monthMap {
                envelopes[account, default: [:]][month, default: .init()].transactions = items.reversed().map { item in
                    let converted = convertToOperating(item.raw, date: month.lastDay, operating: operating, prices: &prices)
                    return LedgerBudgetTransaction(transaction: item.tx, amount: converted)
                }
            }
        }

        // 2. Apply allocate, allocate fill, and income override directives in chronological order
        let orderedDirectives = settings.directives.enumerated().sorted { lhs, rhs in
            if lhs.element.date != rhs.element.date { return lhs.element.date < rhs.element.date }
            let lLine = lhs.element.source?.line ?? 0
            let rLine = rhs.element.source?.line ?? 0
            if lLine != rLine { return lLine < rLine }
            return lhs.offset < rhs.offset
        }.map(\.element)

        struct AllocationKey: Hashable {
            let account: String
            let month: LedgerYearMonth
        }
        var budgetLines: Set<AllocationKey> = []
        var fillLines: Set<AllocationKey> = []

        func repeatMonths(for directive: LedgerBudgetDirective) -> [LedgerYearMonth] {
            guard let repeatUntil = directive.repeatUntil else { return [directive.month] }
            let end: LedgerYearMonth
            switch repeatUntil {
            case .forever: end = endDate
            case .month(let ym): end = min(ym, endDate)
            }
            return LedgerYearMonth.months(from: directive.month, through: end)
        }

        for directive in orderedDirectives {
            let covered = repeatMonths(for: directive)
            switch directive.kind {
            case .allocate(let account, let amount):
                for month in covered {
                    let key = AllocationKey(account: account, month: month)
                    if fillLines.contains(key) {
                        errors.append("Tried to provide a budget for an envelope (\(month.iso) \(account)) that allocates a fill.")
                        continue
                    }
                    var state = envelopes[account, default: [:]][month, default: .init()]
                    state.budgeted.add(amount)
                    state.hasExplicitAllocation = true
                    if let existing = state.explicitAllocation, existing.currency == amount.currency {
                        state.explicitAllocation = .init(number: existing.number + amount.number, currency: amount.currency)
                    } else if state.explicitAllocation == nil {
                        state.explicitAllocation = amount
                    }
                    envelopes[account, default: [:]][month] = state
                    budgetLines.insert(key)
                }

            case .allocateFill(let pattern):
                guard let regex = AnchorRegex(pattern) else { continue }
                var matched = envelopes.keys.filter { regex.matches($0) }
                if let exact = exactAccount(fromPattern: pattern), !envelopes.keys.contains(exact) {
                    matched.append(exact)
                }
                for month in covered {
                    for account in matched {
                        let key = AllocationKey(account: account, month: month)
                        if budgetLines.contains(key) {
                            errors.append("Tried to allocate a fill to an envelope (\(month.iso) \(account)) with an existing budget.")
                            continue
                        }
                        envelopes[account, default: [:]][month, default: .init()].allocateFill = true
                        fillLines.insert(key)
                    }
                }

            case .incomeOverride(let amount):
                for month in covered {
                    var total = LedgerTotals()
                    total.add(amount)
                    incomeByMonth[month, default: .init()].availIncome = total
                }
            }
        }

        // 3. Add starting balance to the first month's available income
        if includeStartingBalance, let firstMonth = months.first {
            incomeByMonth[firstMonth, default: .init()].availIncome.add(startingBalance)
        }

        // 4. Roll forward envelope balances month by month
        for account in envelopes.keys {
            var monthMap = envelopes[account] ?? [:]
            for (index, month) in months.enumerated() {
                var prevAvailable = index == 0 ? LedgerTotals() : (monthMap[months[index - 1]]?.available ?? LedgerTotals())
                if !allowNegativeRollover && !isAllNonNegative(prevAvailable) {
                    let reduced = reduceToPrimaryDecimal(prevAvailable, date: month.lastDay, primary: primary, prices: &prices)
                    if reduced < 0 { prevAvailable = LedgerTotals() }
                }

                var current = monthMap[month] ?? MonthEnvelope()
                current.carryover = prevAvailable
                let available: LedgerTotals
                if current.allocateFill {
                    var needed = prevAvailable
                    needed.add(current.activity)
                    current.budgeted = needed.signed(-1)
                    available = LedgerTotals()
                } else {
                    var sum = prevAvailable
                    sum.add(current.budgeted)
                    sum.add(current.activity)
                    available = sum
                }
                current.available = reduceMixedPositions(available, date: month.lastDay, primary: primary, prices: &prices)
                monthMap[month] = current
            }
            envelopes[account] = monthMap
        }

        // 5. Compute monthly income & To Be Budgeted
        for (index, month) in months.enumerated() {
            var inc = incomeByMonth[month] ?? MonthIncome()
            inc.rolledOver = index == 0 ? LedgerTotals() : (incomeByMonth[months[index - 1]]?.toBeBudgeted ?? LedgerTotals())
            var totalBudgeted = LedgerTotals()
            for monthMap in envelopes.values {
                if let env = monthMap[month] {
                    totalBudgeted.add(env.budgeted)
                }
            }
            inc.budgeted = totalBudgeted.signed(-1)
            var tbb = inc.availIncome
            tbb.add(inc.rolledOver)
            tbb.add(inc.budgeted)
            inc.toBeBudgeted = reduceMixedPositions(tbb, date: month.lastDay, primary: primary, prices: &prices)
            incomeByMonth[month] = inc
        }

        // 6. Build structured monthly reports
        let sortedAllEnvelopes = envelopes.keys.sorted {
            let cmp = $0.localizedCaseInsensitiveCompare($1)
            return cmp == .orderedAscending || (cmp == .orderedSame && $0 < $1)
        }

        let categoryOrder: [LedgerCategory] = [.expenses, .liabilities, .assets, .equity]
        var monthsByKey: [LedgerYearMonth: LedgerBudgetMonth] = [:]

        for month in months {
            let inc = incomeByMonth[month] ?? MonthIncome()
            let incomeDisplay = convertToPrimary(inc.availIncome, date: month.lastDay, primary: primary, prices: &prices)
            let priorDisplay = convertToPrimary(inc.rolledOver, date: month.lastDay, primary: primary, prices: &prices)
            let allocatedDisplay = convertToPrimary(inc.budgeted.signed(-1), date: month.lastDay, primary: primary, prices: &prices)
            let tbbDisplay = convertToPrimary(inc.toBeBudgeted, date: month.lastDay, primary: primary, prices: &prices)

            var visible: [LedgerBudgetEnvelope] = []
            for account in sortedAllEnvelopes {
                guard let state = envelopes[account]?[month] else { continue }
                let show = !state.isEmpty || !state.carryover.values.isEmpty || state.allocateFill || state.hasExplicitAllocation
                guard show else { continue }
                let accounts = Array(mappedAccounts[account] ?? [account]).sorted()
                visible.append(LedgerBudgetEnvelope(
                    account: account,
                    category: document.category(of: account),
                    carryover: state.carryover,
                    allocated: state.budgeted,
                    activity: state.activity,
                    balance: state.available,
                    isAuto: state.allocateFill,
                    hasExplicitAllocation: state.hasExplicitAllocation,
                    explicitAllocation: state.explicitAllocation,
                    scheduledCount: state.scheduledCount,
                    scheduledTotal: state.scheduledTotal,
                    mappedAccounts: accounts,
                    transactions: state.transactions
                ))
            }

            var sections: [LedgerBudgetSection] = []
            var used: Set<String> = []
            for category in categoryOrder {
                let items = visible.filter { $0.category == category }
                guard !items.isEmpty else { continue }
                for item in items { used.insert(item.account) }
                sections.append(makeSection(category: category, title: document.root(for: category), envelopes: items))
            }
            let remaining = visible.filter { !used.contains($0.account) }
            if !remaining.isEmpty {
                sections.append(makeSection(category: nil, title: "Other", envelopes: remaining))
            }

            let orderedEnvelopes = sections.flatMap(\.envelopes)
            monthsByKey[month] = LedgerBudgetMonth(
                month: month,
                income: incomeDisplay,
                priorUnallocated: priorDisplay,
                allocated: allocatedDisplay,
                toBeBudgeted: tbbDisplay,
                sections: sections,
                envelopes: orderedEnvelopes
            )
        }

        return LedgerBudgetReport(
            isConfigured: true,
            months: months,
            currentMonth: currentMonth,
            primaryCurrency: primary,
            operatingCurrencies: operating,
            format: document.presentation.format,
            budgetFile: targetFile(in: document),
            monthsByKey: monthsByKey,
            allEnvelopes: sortedAllEnvelopes,
            mappedAccounts: mappedAccounts,
            errors: errors
        )
    }

    private static func makeSection(category: LedgerCategory?, title: String, envelopes: [LedgerBudgetEnvelope]) -> LedgerBudgetSection {
        var carryover = LedgerTotals()
        var allocated = LedgerTotals()
        var activity = LedgerTotals()
        var balance = LedgerTotals()
        for env in envelopes {
            carryover.add(env.carryover)
            allocated.add(env.allocated)
            activity.add(env.activity)
            balance.add(env.balance)
        }
        return LedgerBudgetSection(
            category: category,
            title: title,
            envelopes: envelopes,
            carryover: carryover,
            allocated: allocated,
            activity: activity,
            balance: balance
        )
    }

    private static func matchesAny(_ text: String, _ regexes: [AnchorRegex]) -> Bool {
        regexes.contains { $0.matches(text) }
    }

    private static func convertToOperating(_ totals: LedgerTotals, date: Date, operating: [String],
                                           prices: inout LedgerPriceBook) -> LedgerTotals {
        var output = LedgerTotals()
        for (currency, number) in totals.values {
            if operating.contains(currency) {
                output.add(.init(number: number, currency: currency))
                continue
            }
            var converted = false
            for target in operating {
                if let rate = prices.rate(currency, target, on: date) {
                    output.add(.init(number: number * rate, currency: target))
                    converted = true
                    break
                }
            }
            if !converted {
                output.add(.init(number: number, currency: currency))
            }
        }
        return output
    }

    private static func convertToPrimary(_ totals: LedgerTotals, date: Date, primary: String,
                                         prices: inout LedgerPriceBook) -> LedgerTotals {
        var output = LedgerTotals()
        for (currency, number) in totals.values {
            if currency == primary {
                output.add(.init(number: number, currency: currency))
            } else if let rate = prices.rate(currency, primary, on: date) {
                output.add(.init(number: number * rate, currency: primary))
            } else {
                output.add(.init(number: number, currency: currency))
            }
        }
        return output
    }

    private static func isAllNonNegative(_ totals: LedgerTotals) -> Bool {
        totals.values.values.allSatisfy { $0 >= 0 }
    }

    private static func reduceToPrimaryDecimal(_ totals: LedgerTotals, date: Date, primary: String,
                                               prices: inout LedgerPriceBook) -> Decimal {
        convertToPrimary(totals, date: date, primary: primary, prices: &prices).values[primary] ?? 0
    }

    private static func reduceMixedPositions(_ totals: LedgerTotals, date: Date, primary: String,
                                             prices: inout LedgerPriceBook) -> LedgerTotals {
        guard totals.values.count >= 2 else { return totals }
        let hasNonNegative = totals.values.values.contains { $0 >= 0 }
        let hasNegative = totals.values.values.contains { $0 < 0 }
        guard hasNonNegative && hasNegative else { return totals }
        return convertToPrimary(totals, date: date, primary: primary, prices: &prices)
    }
}
