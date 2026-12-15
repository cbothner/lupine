import Foundation

enum LedgerDates {
    static let calendar = Calendar(identifier: .gregorian)

    static func parse(_ text: String) -> Date? {
        let parts = text.split(separator: "-")
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]), y > 0,
              let date = calendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        return check.year == y && check.month == m && check.day == d ? date : nil
    }

    static func iso(_ date: Date) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", day.year!, day.month!, day.day!)
    }

    static func adding(_ days: Int, to date: Date) -> Date {
        calendar.date(byAdding: .day, value: days, to: date)!
    }
}

enum LedgerMath {
    /// Beancount books cost and price arithmetic in Python's 28-digit, half-even decimal context.
    static func booked(_ number: Decimal) -> Decimal {
        guard number != 0, !number.isNaN else { return number }
        let magnitude = abs(number)
        var power = Int(floor(log10(NSDecimalNumber(decimal: magnitude).doubleValue)))
        let boundary = Decimal(sign: .plus, exponent: power, significand: 1)
        if magnitude < boundary { power -= 1 }
        else if magnitude >= boundary * 10 { power += 1 }
        var source = number
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 27 - power, .bankers)
        return rounded
    }
}

struct LedgerAmount: Hashable, Sendable {
    var number: Decimal
    var currency: String

    var source: String { "\(number) \(currency)" }
    var formatted: String { LedgerFormat.standard.amount(self, exact: true) }
}

struct LedgerTotals: Equatable, Sendable {
    private(set) var values: [String: Decimal] = [:]

    mutating func add(_ amount: LedgerAmount, factor: Decimal = 1, keepZero: Bool = false) {
        let value = values[amount.currency, default: 0] + amount.number * factor
        values[amount.currency] = value == 0 && !keepZero ? nil : value
    }

    mutating func includeZero(_ code: String) {
        if values[code] == nil { values[code] = 0 }
    }

    mutating func add(_ other: LedgerTotals, factor: Decimal = 1) {
        for (currency, number) in other.values { add(.init(number: number, currency: currency), factor: factor, keepZero: number == 0) }
    }

    func signed(_ factor: Decimal) -> Self {
        var result = Self()
        result.add(self, factor: factor)
        return result
    }

    func amounts(preferred: String?) -> [LedgerAmount] {
        values.keys.sorted { LedgerFormat.compareCurrencies($0, $1, preferred: preferred) }
            .map { .init(number: values[$0]!, currency: $0) }
    }
}

struct LedgerFormat: Sendable {
    var places: [String: Int] = [:]
    var localeIdentifier: String?

    func number(_ value: Decimal, currency: String, exact: Bool = false, signed: Bool = false) -> String {
        let configured = exact ? nil : places[currency] ?? places["*"]
        let minimum = configured ?? Self.fiat[currency] ?? 0
        let maximum = configured ?? (exact ? max(minimum, -value.exponent) : Self.fiat[currency] ?? 10)
        let format = Decimal.FormatStyle.number.precision(.fractionLength(minimum...maximum))
            .sign(strategy: signed ? .always(includingZero: false) : .automatic)
            .locale(localeIdentifier.map(Locale.init(identifier:)) ?? .current)
        return value.formatted(format).replacingOccurrences(of: "-", with: "−")
    }

    func amount(_ value: LedgerAmount, exact: Bool = false, signed: Bool = false) -> String {
        "\(number(value.number, currency: value.currency, exact: exact, signed: signed)) \(value.currency)"
    }

    static var standard: Self { .init() }
    static func isMoney(_ code: String) -> Bool { fiat[code] != nil }

    static func compareCurrencies(_ lhs: String, _ rhs: String, preferred: String?) -> Bool {
        if lhs == preferred { return rhs != preferred }
        if rhs == preferred { return false }
        let lhsMoney = isMoney(lhs)
        let rhsMoney = isMoney(rhs)
        if lhsMoney != rhsMoney { return lhsMoney }
        return lhs < rhs
    }
    private static let fiat: [String: Int] = [
        "CAD": 2, "USD": 2, "EUR": 2, "GBP": 2, "AUD": 2, "CHF": 2, "NZD": 2, "HKD": 2,
        "MXN": 2, "CNY": 2, "INR": 2, "NOK": 2, "SEK": 2, "DKK": 2, "JPY": 0, "KRW": 0
    ]

}

struct LedgerLotCost: Hashable, Sendable {
    var rate: LedgerAmount
    var date: Date
    var label: String?
}

struct LedgerPosition: Hashable, Sendable {
    var units: LedgerAmount
    var cost: LedgerLotCost?

    var atCost: LedgerAmount {
        guard let cost else { return units }
        return .init(number: LedgerMath.booked(units.number * cost.rate.number), currency: cost.rate.currency)
    }
}

struct LedgerCostSpec: Sendable {
    var per: Decimal?
    var total: Decimal?
    var currency: String?
    var date: Date?
    var label: String?
    var merge = false

    func rate(for units: LedgerAmount) -> LedgerAmount? {
        guard let currency else { return nil }
        if let total {
            let count = abs(units.number)
            guard count != 0 else { return nil }
            let extended = per.map { LedgerMath.booked(total + LedgerMath.booked($0 * count)) } ?? total
            return .init(number: LedgerMath.booked(extended / count), currency: currency)
        }
        return per.map { .init(number: $0, currency: currency) }
    }
}

struct LedgerPosting: Sendable {
    var account: String
    var units: LedgerAmount?
    var unitPlaces: Int? = nil
    var currencyHint: String? = nil
    var cost: LedgerCostSpec? = nil
    var price: LedgerAmount? = nil
    var totalPrice = false
    var positions: [LedgerPosition] = []
    var annotation: String = ""
    var reducesLot = false
    var meta: [String: String] = [:]

    var unitPrice: LedgerAmount? {
        guard var price else { return nil }
        if totalPrice, let units, units.number != 0 { price.number = LedgerMath.booked(price.number / abs(units.number)) }
        return price
    }

    var weights: [LedgerAmount] {
        guard let units else { return [] }
        if cost != nil { return positions.map(\.atCost) }
        if let price {
            return [.init(number: totalPrice ? (units.number < 0 ? -price.number : price.number) : units.number * price.number,
                          currency: price.currency)]
        }
        return [units]
    }
}

struct LedgerSource: Hashable, Sendable {
    var path: String
    var line: Int
    var bytes: Range<Int>
    var original: Data

    var text: String {
        String(decoding: original, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .newlines)
    }
}

struct LedgerTransaction: Identifiable, Sendable {
    var id: String
    var date: Date
    var flag: String
    var payee: String
    var narration: String
    var tags: [String]
    var postings: [LedgerPosting]
    var meta: [String: String] = [:]
    var source: LedgerSource?

    var title: String { !payee.isEmpty ? payee : (!narration.isEmpty ? narration : "Transaction") }
    var headline: String { !payee.isEmpty && !narration.isEmpty ? payee + " • " + narration : title }
}

struct LedgerPrice: Sendable {
    var date: Date
    var currency: String
    var quote: LedgerAmount
    var implicit = false
}

struct LedgerPriceSource: Hashable, Sendable {
    var quoteCurrency: String
    var provider: String
    var ticker: String
    var invert = false
}

struct LedgerAccount: Sendable {
    var name: String
    var opened: Date? = nil
    var closed: Date? = nil
    var currencies: [String] = []
    var booking: String? = nil

    func isOpen(on day: Date) -> Bool {
        (opened ?? .distantPast) <= day && day < (closed ?? .distantFuture)
    }

    func accepts(_ currency: String) -> Bool {
        currencies.isEmpty || currencies.contains(currency)
    }
}

enum LedgerCategory: String, CaseIterable, Hashable, Sendable {
    case income = "Income", expenses = "Expenses", assets = "Assets", liabilities = "Liabilities", equity = "Equity"

    var displaySign: Decimal {
        switch self {
        case .income, .liabilities, .equity: -1
        case .expenses, .assets: 1
        }
    }

    var symbol: String {
        switch self {
        case .income: "arrow.down.left"
        case .expenses: "arrow.up.right"
        case .assets: "wallet.bifold"
        case .liabilities: "creditcard"
        case .equity: "square.stack"
        }
    }
}

struct LedgerNotice: Identifiable, Sendable {
    var path: String
    var line: Int
    var message: String

    var id: String { "\(path):\(line):\(message)" }
    var location: String { line > 0 ? "\(path):\(line)" : path }
}

struct LedgerBookingOptions: Sendable {
    var method = "FIFO"
    var tolerance: [String: Decimal] = [:]
    var toleranceMultiplier = Decimal(string: "0.5")!
    var inferToleranceFromCost = false
    var rounding: String?
    var implicitPrices = false
    var autoOpenParents: Set<String> = []
}

struct LedgerPresentation: Sendable {
    var format = LedgerFormat.standard
    var collapsePatterns: [String] = []
    var collapseMetadata: [String: Bool] = [:]
    var showClosed = false

    func collapsed(in paths: Set<String>) -> Set<String> {
        let patterns = collapsePatterns.compactMap { try? NSRegularExpression(pattern: $0) }
        return Set(paths.filter { path in
            if let flag = collapseMetadata[path] { return flag }
            let range = NSRange(path.startIndex..., in: path)
            return patterns.contains { $0.firstMatch(in: path, range: range) != nil }
        })
    }
}

struct LedgerOpeningValue: Sendable {
    var date: Date
    var account: String?
    var commodity: String
    var value: LedgerAmount
    var observedQuantity: Decimal?
}

struct LedgerACBSettings: Sendable {
    var residencyDates: Set<Date> = []
    var openingValues: [LedgerOpeningValue] = []
    var accountRoots: Set<String> = []
}

enum LedgerGainBasis: String, CaseIterable, Identifiable, Sendable {
    case lots = "Lots", acb = "Canadian ACB"
    var id: Self { self }
}

struct LedgerYearMonth: Hashable, Comparable, Identifiable, Sendable {
    var year: Int
    var month: Int

    var id: String { iso }
    var iso: String { String(format: "%04d-%02d", year, month) }

    init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    init(_ date: Date) {
        let parts = LedgerDates.calendar.dateComponents([.year, .month], from: date)
        year = parts.year!
        month = parts.month!
    }

    static func parse(_ text: String) -> Self? {
        let parts = text.split(separator: "-")
        guard parts.count == 2, parts[0].count == 4, parts[1].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), y > 0, (1...12).contains(m) else { return nil }
        return .init(year: y, month: m)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.year != rhs.year ? lhs.year < rhs.year : lhs.month < rhs.month
    }

    var firstDay: Date {
        LedgerDates.calendar.date(from: DateComponents(year: year, month: month, day: 1))!
    }

    var lastDay: Date {
        let interval = LedgerDates.calendar.dateInterval(of: .month, for: firstDay)!
        return LedgerDates.adding(-1, to: interval.end)
    }

    func adding(months delta: Int) -> Self {
        let total = year * 12 + (month - 1) + delta
        let y = total >= 0 ? total / 12 : (total - 11) / 12
        let m = total - y * 12 + 1
        return .init(year: y, month: m)
    }

    var previous: Self { adding(months: -1) }
    var next: Self { adding(months: 1) }

    static func months(from start: Self, through end: Self) -> [Self] {
        guard start <= end else { return [] }
        var result: [Self] = []
        var current = start
        while current <= end {
            result.append(current)
            current = current.next
        }
        return result
    }
}

enum LedgerBudgetRepeatEnd: Hashable, Comparable, Sendable {
    case month(LedgerYearMonth)
    case forever

    static func < (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.month(let a), .month(let b)): a < b
        case (.month, .forever): true
        case (.forever, _): false
        }
    }
}

struct LedgerBudgetMapping: Hashable, Sendable {
    var pattern: String
    var account: String
}

struct LedgerBudgetDirective: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case allocate(account: String, amount: LedgerAmount)
        case allocateFill(pattern: String)
        case incomeOverride(amount: LedgerAmount)
    }

    var date: Date
    var month: LedgerYearMonth
    var kind: Kind
    var repeatUntil: LedgerBudgetRepeatEnd?
    var source: LedgerSource?

    var effectiveEnd: LedgerBudgetRepeatEnd { repeatUntil ?? .month(month) }
}

struct LedgerBudgetSettings: Sendable {
    var enabled = false
    var extensionDate: LedgerYearMonth?
    var startDate: LedgerYearMonth?
    var monthsAhead: Int?
    var allowNegativeRollover: Bool?
    var includeStartingBalance: Bool?
    var budgetAccounts: [String] = []
    var ignoreAccounts: [String] = []
    var incomeAccounts: [String] = []
    var mappings: [LedgerBudgetMapping] = []
    var currencies: [String] = []
    var directives: [LedgerBudgetDirective] = []
    var files: [String] = []

    var isConfigured: Bool {
        enabled || startDate != nil || !budgetAccounts.isEmpty || !directives.isEmpty
    }

    var effectiveStartDate: LedgerYearMonth {
        startDate ?? extensionDate ?? LedgerYearMonth(year: 1970, month: 1)
    }

    mutating func merge(_ other: LedgerBudgetSettings) {
        enabled = enabled || other.enabled
        if let value = other.extensionDate { extensionDate = value }
        if let value = other.startDate { startDate = value }
        if let value = other.monthsAhead { monthsAhead = value }
        if let value = other.allowNegativeRollover { allowNegativeRollover = value }
        if let value = other.includeStartingBalance { includeStartingBalance = value }
        budgetAccounts += other.budgetAccounts
        ignoreAccounts += other.ignoreAccounts
        incomeAccounts += other.incomeAccounts
        mappings += other.mappings
        for code in other.currencies where !currencies.contains(code) { currencies.append(code) }
        directives += other.directives
        for file in other.files where !files.contains(file) { files.append(file) }
    }
}

struct LedgerBalanceAssertion: Identifiable, Hashable, Sendable {
    var date: Date
    var account: String
    var amount: LedgerAmount
    var tolerance: Decimal? = nil
    var passed: Bool = true
    var actual: Decimal? = nil
    var path: String
    var line: Int

    var id: String { "\(path):\(line)" }
}

struct LedgerNote: Identifiable, Hashable, Sendable {
    var date: Date
    var account: String
    var comment: String
    var path: String
    var line: Int

    var id: String { "\(path):\(line)" }
}

struct LedgerImportSettings: Equatable, Sendable {
    var importConfig: String? = nil
    var importDirs: [String] = []
}

struct LedgerDocument: Sendable {
    var root = "ledger.beancount"
    var files: [String] = []
    var transactions: [LedgerTransaction] = []
    var balanceAssertions: [LedgerBalanceAssertion] = []
    var notes: [LedgerNote] = []
    var prices: [LedgerPrice] = []
    var priceFiles: [String] = []
    var commodityPrices: [String: [LedgerPriceSource]] = [:]
    var datedEntries: Set<Date> = []
    var accounts: [String: LedgerAccount] = [:]
    var operatingCurrencies: [String] = []
    var roots: [LedgerCategory: String] = [:]
    var notices: [LedgerNotice] = []
    var booking = LedgerBookingOptions()
    var presentation = LedgerPresentation()
    var acb = LedgerACBSettings()
    var budget = LedgerBudgetSettings()
    var importSettings = LedgerImportSettings()

    func root(for category: LedgerCategory) -> String { roots[category] ?? category.rawValue }

    func category(of account: String) -> LedgerCategory? {
        let root = account.prefix(while: { $0 != ":" })
        return LedgerCategory.allCases.first { root == self.root(for: $0) }
    }

    static func contains(_ account: String, in parent: String) -> Bool {
        account == parent || account.hasPrefix(parent + ":")
    }
}

enum LedgerValueMode: String, CaseIterable, Identifiable, Sendable {
    case cost = "Cost", market = "Market", units = "Units", cad = "CAD", usd = "USD"

    var id: Self { self }
    var currency: String? { self == .cad || self == .usd ? rawValue : nil }
    var label: String {
        switch self {
        case .cost: "Cost"
        case .market: "Market value"
        case .units: "Units"
        case .cad, .usd: "Convert to \(rawValue)"
        }
    }
}

struct LedgerPeriod: Hashable, Sendable {
    var start: Date?
    var end: Date

    func includes(_ date: Date) -> Bool { date >= start ?? .distantPast && date <= end }
}

enum LedgerChartCadence: Hashable, Sendable {
    case daily, monthly

    static func inferred(for period: LedgerPeriod) -> Self {
        guard let start = period.start,
              let cutoff = LedgerDates.calendar.date(byAdding: .month, value: -3, to: period.end) else { return .monthly }
        return start >= cutoff ? .daily : .monthly
    }

    func bucketEnds(from start: Date, through end: Date) -> [Date] {
        var ends: [Date] = []
        var day = min(start, end)
        while true {
            let bucketEnd: Date
            switch self {
            case .daily: bucketEnd = day
            case .monthly:
                let nextMonth = LedgerDates.calendar.dateInterval(of: .month, for: day)!.end
                bucketEnd = min(end, LedgerDates.adding(-1, to: nextMonth))
            }
            ends.append(bucketEnd)
            if bucketEnd >= end { return ends }
            day = min(LedgerDates.adding(1, to: bucketEnd), end)
        }
    }
}

enum LedgerRange: String, CaseIterable, Identifiable {
    case month = "This month", lastMonth = "Last month", quarter = "Last 3 months", year = "This year", all = "All time", custom = "Custom"

    var id: Self { self }

    func chartCadence(for period: LedgerPeriod) -> LedgerChartCadence {
        switch self {
        case .month, .lastMonth, .quarter: .daily
        case .year, .all: .monthly
        case .custom: LedgerChartCadence.inferred(for: period)
        }
    }

    func period(today: Date, custom: LedgerPeriod) -> LedgerPeriod {
        let cal = LedgerDates.calendar
        switch self {
        case .month:
            let month = cal.dateInterval(of: .month, for: today)!
            return .init(start: month.start, end: LedgerDates.adding(-1, to: month.end))
        case .lastMonth:
            let end = LedgerDates.adding(-1, to: cal.dateInterval(of: .month, for: today)!.start)
            return .init(start: cal.dateInterval(of: .month, for: end)?.start, end: end)
        case .quarter:
            return .init(start: cal.date(byAdding: .month, value: -3, to: today), end: today)
        case .year:
            return .init(start: cal.dateInterval(of: .year, for: today)?.start, end: today)
        case .all:
            return .init(start: nil, end: today)
        case .custom:
            return custom
        }
    }
}
