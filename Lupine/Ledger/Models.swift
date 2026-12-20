import Foundation

enum LedgerDates {
    static let calendar = Calendar(identifier: .gregorian)
    private static let fastTable = TimeZoneFastTable(timeZone: calendar.timeZone)

    private struct TimeZoneFastTable: Sendable {
        let fixedOffset: Int?
        let transitions: [Int64]
        let offsets: [Int]

        init(timeZone: TimeZone) {
            let startUnix: Int64 = 0
            let endUnix: Int64 = 2_556_144_000 // 2051-01-01T00:00:00Z
            let probe1900 = Date(timeIntervalSince1970: -2_208_988_800)
            if timeZone.nextDaylightSavingTimeTransition(after: probe1900) == nil {
                let off0 = timeZone.secondsFromGMT(for: probe1900)
                let off1 = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: 0))
                let off2 = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(endUnix)))
                if off0 == off1 && off1 == off2 {
                    fixedOffset = off0
                    transitions = []
                    offsets = []
                    return
                }
            }
            fixedOffset = nil
            var ts: [Int64] = [startUnix]
            var offs: [Int] = []
            var cursor = Date(timeIntervalSince1970: Double(startUnix))
            while let next = timeZone.nextDaylightSavingTimeTransition(after: cursor) {
                guard next > cursor else { break }
                let nextUnix = Int64(next.timeIntervalSince1970)
                if nextUnix >= endUnix { break }
                if nextUnix > ts[ts.count - 1] {
                    let mid = Double(ts[ts.count - 1] + (nextUnix - ts[ts.count - 1]) / 2)
                    offs.append(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: mid)))
                    ts.append(nextUnix)
                }
                cursor = next
            }
            let tailMid = Double(ts[ts.count - 1] + max(1, (endUnix - ts[ts.count - 1]) / 2))
            offs.append(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: tailMid)))
            ts.append(endUnix)
            transitions = ts
            offsets = offs
        }

        @inline(__always)
        func midnightDate(year y: Int, month m: Int, day d: Int) -> Date? {
            if let fixedOffset {
                guard y >= 1900 && y <= 2200 else { return nil }
                let days = LedgerDates.daysFromUnixEpoch(year: y, month: m, day: d)
                return Date(timeIntervalSince1970: Double(Int64(days) * 86_400 - Int64(fixedOffset)))
            }
            guard y >= 1971 && y <= 2050, transitions.count >= 2 else { return nil }
            let days = LedgerDates.daysFromUnixEpoch(year: y, month: m, day: d)
            let utcMidnight = Int64(days) * 86_400
            var lo = 0
            var hi = transitions.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) >> 1
                if transitions[mid] <= utcMidnight { lo = mid } else { hi = mid - 1 }
            }
            guard lo < offsets.count else { return nil }
            let left = transitions[lo]
            let right = transitions[lo + 1]
            let margin: Int64 = 129_600 // 36 hours clear of any DST transition
            if utcMidnight >= left + margin && utcMidnight <= right - margin {
                return Date(timeIntervalSince1970: Double(utcMidnight - Int64(offsets[lo])))
            }
            return nil
        }

        @inline(__always)
        func civilComponents(of date: Date) -> (year: Int, month: Int, day: Int)? {
            let unix = Int64(floor(date.timeIntervalSince1970))
            let offset: Int
            if let fixedOffset {
                guard unix >= -2_208_988_800 && unix <= 7_258_118_400 else { return nil }
                offset = fixedOffset
            } else {
                guard unix >= 0, transitions.count >= 2, unix < transitions[transitions.count - 1] else { return nil }
                var lo = 0
                var hi = transitions.count - 1
                while lo < hi {
                    let mid = (lo + hi + 1) >> 1
                    if transitions[mid] <= unix { lo = mid } else { hi = mid - 1 }
                }
                guard lo < offsets.count, unix > transitions[lo], unix < transitions[lo + 1] else { return nil }
                offset = offsets[lo]
            }
            let local = unix + Int64(offset)
            let days = local >= 0 ? Int(local / 86_400) : Int((local - 86_399) / 86_400)
            return LedgerDates.civilFromUnixDays(days)
        }
    }

    @inline(__always)
    static func isLeapYear(_ y: Int) -> Bool {
        (y & 3 == 0) && (y % 100 != 0 || y % 400 == 0)
    }

    @inline(__always)
    static func daysInMonth(year y: Int, month m: Int) -> Int {
        switch m {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(y) ? 29 : 28
        default: return 0
        }
    }

    @inline(__always)
    static func daysFromUnixEpoch(year y0: Int, month m: Int, day d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    @inline(__always)
    static func civilFromUnixDays(_ z0: Int) -> (year: Int, month: Int, day: Int) {
        let z = z0 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        return (y + (m <= 2 ? 1 : 0), m, d)
    }

    @inline(__always)
    static func date(year y: Int, month m: Int, day d: Int) -> Date? {
        guard y > 0, m >= 1, m <= 12, d >= 1, d <= daysInMonth(year: y, month: m) else { return nil }
        if let fast = fastTable.midnightDate(year: y, month: m, day: d) {
            return fast
        }
        guard let date = calendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        return check.year == y && check.month == m && check.day == d ? date : nil
    }

    @inline(__always)
    static func parseUTF8(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, count: Int) -> Date? {
        guard count == 10, bytes[start + 4] == 45, bytes[start + 7] == 45 else { return nil }
        let y0 = Int(bytes[start]) - 48
        let y1 = Int(bytes[start + 1]) - 48
        let y2 = Int(bytes[start + 2]) - 48
        let y3 = Int(bytes[start + 3]) - 48
        let m0 = Int(bytes[start + 5]) - 48
        let m1 = Int(bytes[start + 6]) - 48
        let d0 = Int(bytes[start + 8]) - 48
        let d1 = Int(bytes[start + 9]) - 48
        guard (y0 | y1 | y2 | y3 | m0 | m1 | d0 | d1) >= 0,
              y0 <= 9, y1 <= 9, y2 <= 9, y3 <= 9,
              m0 <= 9, m1 <= 9, d0 <= 9, d1 <= 9 else { return nil }
        return date(year: y0 * 1000 + y1 * 100 + y2 * 10 + y3, month: m0 * 10 + m1, day: d0 * 10 + d1)
    }

    static func parse(_ text: String) -> Date? {
        var copy = text
        if let fast = copy.withUTF8({ bytes -> Date? in
            parseUTF8(bytes, start: 0, count: bytes.count)
        }) {
            return fast
        }
        return nil
    }

    @inline(__always)
    static func civilComponents(of date: Date) -> (year: Int, month: Int, day: Int) {
        if let fast = fastTable.civilComponents(of: date) { return fast }
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return (day.year!, day.month!, day.day!)
    }

    static func iso(_ date: Date) -> String {
        let (y, m, d) = civilComponents(of: date)
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    static func adding(_ days: Int, to date: Date) -> Date {
        calendar.date(byAdding: .day, value: days, to: date)!
    }
}

enum LedgerMath {
    private static let pow10Table128: [(hi: UInt64, lo: UInt64)] = {
        var table: [(hi: UInt64, lo: UInt64)] = [(0, 1)]
        table.reserveCapacity(39)
        for _ in 1 ... 38 {
            let prev = table[table.count - 1]
            let (loCarry, lo) = prev.lo.multipliedFullWidth(by: 10)
            let hi = prev.hi &* 10 &+ loCarry
            table.append((hi, lo))
        }
        return table
    }()

    /// Beancount books cost and price arithmetic in Python's 28-digit, half-even decimal context.
    @inline(__always)
    static func booked(_ number: Decimal) -> Decimal {
        // Any Decimal with _length <= 5 has mantissa < 2^80 (~1.2e24), i.e. <= 25 significant digits < 28.
        let len = number._length
        guard len > 5 else { return number }
        let m = number._mantissa
        // Only words 0..<len are initialized in Foundation's NSDecimal.
        let lo = UInt64(m.0) | (UInt64(m.1) << 16) | (UInt64(m.2) << 32) | (UInt64(m.3) << 48)
        var hi = UInt64(m.4) | (UInt64(m.5) << 16)
        if len > 6 { hi |= UInt64(m.6) << 32 }
        if len > 7 { hi |= UInt64(m.7) << 48 }
        let bits = hi != 0 ? (128 - hi.leadingZeroBitCount) : (64 - lo.leadingZeroBitCount)
        var digits = (bits * 1233) >> 12
        while digits <= 38 {
            let p = pow10Table128[digits]
            if hi > p.hi || (hi == p.hi && lo >= p.lo) {
                digits += 1
            } else {
                break
            }
        }
        guard digits > 28 else { return number }
        let power = (digits - 1) + Int(number._exponent)
        var source = number
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 27 - power, .bankers)
        return rounded
    }

    @inline(__always)
    static func makeCompactDecimal(mantissa: UInt64, places: Int, negative: Bool) -> Decimal? {
        if mantissa == 0 { return 0 }
        var m = mantissa
        var exp = -places
        while m % 10 == 0 {
            m /= 10
            exp += 1
        }
        guard exp >= -128 && exp <= 127 else { return nil }
        let w0 = UInt16(truncatingIfNeeded: m)
        let w1 = UInt16(truncatingIfNeeded: m >> 16)
        let w2 = UInt16(truncatingIfNeeded: m >> 32)
        let w3 = UInt16(truncatingIfNeeded: m >> 48)
        let length: UInt32 = w3 != 0 ? 4 : (w2 != 0 ? 3 : (w1 != 0 ? 2 : 1))
        return Decimal(
            _exponent: Int32(exp),
            _length: length,
            _isNegative: negative ? 1 : 0,
            _isCompact: 1,
            _reserved: 0,
            _mantissa: (w0, w1, w2, w3, 0, 0, 0, 0)
        )
    }

    /// Exact O(1) check whether two compacted Decimals are additive inverses (`a + b == 0`).
    /// Returns `false` if uncertain (caller may fall back to `a + b == 0`).
    @inline(__always)
    static func areFastOpposites(_ a: Decimal, _ b: Decimal) -> Bool {
        if a._length == 0 && b._length == 0 {
            return a._isNegative == 0 && b._isNegative == 0
        }
        guard a._isCompact != 0 && b._isCompact != 0
            && a._isNegative != b._isNegative
            && a._length == b._length
            && a._exponent == b._exponent else { return false }
        let len = a._length
        if a._mantissa.0 != b._mantissa.0 { return false }
        if len == 1 { return true }
        if a._mantissa.1 != b._mantissa.1 { return false }
        if len == 2 { return true }
        if a._mantissa.2 != b._mantissa.2 { return false }
        if len == 3 { return true }
        if a._mantissa.3 != b._mantissa.3 { return false }
        if len == 4 { return true }
        return a._mantissa.4 == b._mantissa.4
            && a._mantissa.5 == b._mantissa.5
            && a._mantissa.6 == b._mantissa.6
            && a._mantissa.7 == b._mantissa.7
    }
}

/// Lossless fast decimal accumulator: accumulates 0-2 decimal place amounts in scaled `Int64`
/// cents (~1.5 ns/op) and seamlessly handles arbitrary precision or huge values via `Decimal`.
struct FastDecimalSum {
    private var scaledCents: Int64 = 0
    private var overflow: Decimal = 0
    private var hasOverflow = false

    @inline(__always)
    mutating func add(_ d: Decimal) {
        if d._length == 0 {
            if d._isNegative != 0 { overflow += d; hasOverflow = true }
            return
        }
        let exp = d._exponent
        if d._length <= 2 && exp >= -2 && exp <= 6 {
            let raw = Int64(d._mantissa.0) | (Int64(d._mantissa.1) << 16)
            let scale: Int64
            switch exp {
            case -2: scale = 1
            case -1: scale = 10
            case 0:  scale = 100
            case 1:  scale = 1_000
            case 2:  scale = 10_000
            case 3:  scale = 100_000
            case 4:  scale = 1_000_000
            case 5:  scale = 10_000_000
            case 6:  scale = 100_000_000
            default: scale = 0
            }
            let delta = d._isNegative != 0 ? -(raw &* scale) : (raw &* scale)
            let (sum, ov) = scaledCents.addingReportingOverflow(delta)
            if !ov {
                scaledCents = sum
                return
            }
        }
        overflow += d
        hasOverflow = true
    }

    @inline(__always)
    mutating func addNegated(_ d: Decimal) {
        if d._length == 0 {
            if d._isNegative != 0 { overflow -= d; hasOverflow = true }
            return
        }
        let exp = d._exponent
        if d._length <= 2 && exp >= -2 && exp <= 6 {
            let raw = Int64(d._mantissa.0) | (Int64(d._mantissa.1) << 16)
            let scale: Int64
            switch exp {
            case -2: scale = 1
            case -1: scale = 10
            case 0:  scale = 100
            case 1:  scale = 1_000
            case 2:  scale = 10_000
            case 3:  scale = 100_000
            case 4:  scale = 1_000_000
            case 5:  scale = 10_000_000
            case 6:  scale = 100_000_000
            default: scale = 0
            }
            let delta = d._isNegative != 0 ? (raw &* scale) : -(raw &* scale)
            let (sum, ov) = scaledCents.addingReportingOverflow(delta)
            if !ov {
                scaledCents = sum
                return
            }
        }
        overflow -= d
        hasOverflow = true
    }

    @inline(__always)
    var isExactZero: Bool {
        if !hasOverflow { return scaledCents == 0 }
        return decimalValue == 0
    }

    var decimalValue: Decimal {
        let base: Decimal
        if scaledCents == 0 {
            base = 0
        } else {
            let neg = scaledCents < 0
            let mag: UInt64 = neg ? UInt64(bitPattern: 0 &- scaledCents) : UInt64(bitPattern: scaledCents)
            base = LedgerMath.makeCompactDecimal(mantissa: mag, places: 2, negative: neg) ?? (Decimal(scaledCents) / 100)
        }
        return hasOverflow ? (base + overflow) : base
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
        let delta: Decimal
        if factor == 1 {
            delta = amount.number
        } else if factor == -1 {
            delta = -amount.number
        } else {
            delta = amount.number * factor
        }
        let value = values[amount.currency, default: 0] + delta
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

    @inline(__always)
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.date == rhs.date && lhs.label == rhs.label && lhs.rate == rhs.rate
    }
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
    var costedPositions: [LedgerPosition] = []
    var annotation: String = ""
    var reducesLot = false
    var meta: [String: String] = [:]

    init(account: String, units: LedgerAmount? = nil, unitPlaces: Int? = nil, currencyHint: String? = nil,
         cost: LedgerCostSpec? = nil, price: LedgerAmount? = nil, totalPrice: Bool = false,
         positions: [LedgerPosition] = [], annotation: String = "", reducesLot: Bool = false, meta: [String: String] = [:]) {
        self.account = account
        self.units = units
        self.unitPlaces = unitPlaces
        self.currencyHint = currencyHint
        self.cost = cost
        self.price = price
        self.totalPrice = totalPrice
        self.annotation = annotation
        self.reducesLot = reducesLot
        self.meta = meta
        self.positions = positions
    }

    @inline(__always)
    var isResolved: Bool {
        !costedPositions.isEmpty || (cost == nil && units != nil)
    }

    var positions: [LedgerPosition] {
        get {
            if !costedPositions.isEmpty { return costedPositions }
            if cost == nil, let units { return [.init(units: units, cost: nil)] }
            return []
        }
        set {
            if cost == nil, newValue.count == 1, newValue[0].cost == nil, newValue[0].units == units {
                costedPositions = []
            } else {
                costedPositions = newValue
            }
        }
    }

    var unitPrice: LedgerAmount? {
        guard var price else { return nil }
        if totalPrice, let units, units.number != 0 { price.number = LedgerMath.booked(price.number / abs(units.number)) }
        return price
    }

    @inline(__always)
    func forEachPosition(_ body: (LedgerPosition) -> Void) {
        if !costedPositions.isEmpty {
            for pos in costedPositions { body(pos) }
        } else if cost == nil, let units {
            body(.init(units: units, cost: nil))
        }
    }

    @inline(__always)
    func forEachWeight(_ body: (LedgerAmount) -> Void) {
        guard let units else { return }
        if cost != nil {
            for pos in costedPositions { body(pos.atCost) }
            return
        }
        if let price {
            body(.init(number: totalPrice ? (units.number < 0 ? -price.number : price.number) : units.number * price.number,
                       currency: price.currency))
            return
        }
        body(units)
    }

    var weights: [LedgerAmount] {
        guard let units else { return [] }
        if cost != nil { return costedPositions.map(\.atCost) }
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
    var prebalanced: Bool = false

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
        let parts = LedgerDates.civilComponents(of: date)
        year = parts.year
        month = parts.month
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
        enabled || hasEnvelopeDirectives
    }

    var hasEnvelopeDirectives: Bool {
        !files.isEmpty || startDate != nil || !budgetAccounts.isEmpty || !directives.isEmpty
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
    var priceIndex: LedgerPriceIndex? = nil

    func root(for category: LedgerCategory) -> String { roots[category] ?? category.rawValue }

    func category(of account: String) -> LedgerCategory? {
        let root = account.prefix(while: { $0 != ":" })
        return LedgerCategory.allCases.first { root == self.root(for: $0) }
    }

    static func contains(_ account: String, in parent: String) -> Bool {
        let a = account.utf8
        let p = parent.utf8
        let pCount = p.count
        let aCount = a.count
        guard aCount >= pCount else { return false }
        if aCount == pCount { return account == parent }
        return account.hasPrefix(parent) && a[a.index(a.startIndex, offsetBy: pCount)] == 58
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

    static func calendarYear(_ year: Int) -> LedgerPeriod? {
        let cal = LedgerDates.calendar
        guard let anchor = cal.date(from: DateComponents(year: year, month: 1, day: 1)),
              let interval = cal.dateInterval(of: .year, for: anchor) else { return nil }
        return .init(start: interval.start, end: LedgerDates.adding(-1, to: interval.end))
    }

    static func calendarMonth(containing date: Date) -> LedgerPeriod? {
        let cal = LedgerDates.calendar
        guard let interval = cal.dateInterval(of: .month, for: date) else { return nil }
        return .init(start: interval.start, end: LedgerDates.adding(-1, to: interval.end))
    }

    var exactCalendarYear: Int? {
        guard let start else { return nil }
        let cal = LedgerDates.calendar
        let s = cal.dateComponents([.year, .month, .day], from: start)
        let e = cal.dateComponents([.year, .month, .day], from: end)
        guard let year = s.year, s.year == e.year,
              s.month == 1, s.day == 1,
              e.month == 12, e.day == 31 else { return nil }
        return year
    }

    var exactCalendarMonth: Date? {
        guard let start else { return nil }
        let cal = LedgerDates.calendar
        guard let interval = cal.dateInterval(of: .month, for: start),
              cal.isDate(start, inSameDayAs: interval.start),
              cal.isDate(end, inSameDayAs: LedgerDates.adding(-1, to: interval.end)) else { return nil }
        return interval.start
    }

    static func previousYears(firstDate: Date?, today: Date) -> [Int] {
        guard let firstDate else { return [] }
        let cal = LedgerDates.calendar
        let currentYear = cal.component(.year, from: today)
        let firstYear = cal.component(.year, from: firstDate)
        guard firstYear < currentYear else { return [] }
        return Array((firstYear..<currentYear).reversed())
    }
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
