import Foundation

/// Journal scroll identity is a day, never a source line that an edit can move.
enum LedgerJournalAnchor {
    /// Only intervene when the visible day was deleted. Keep surviving anchors untouched.
    /// Equal-distance ties prefer the older day, following the journal's reading direction.
    static func fallback(for anchor: Date?, surviving dates: [Date]) -> Date? {
        guard let anchor, !dates.contains(anchor) else { return nil }
        return dates.min {
            let left = abs($0.timeIntervalSince(anchor))
            let right = abs($1.timeIntervalSince(anchor))
            return left == right ? $0 < $1 : left < right
        }
    }

    /// Resolves a requested calendar date to an existing journal day (exact match, or nearest
    /// day with equal-distance ties preferring the older day to match `fallback`).
    static func target(for date: Date, in dates: [Date]) -> Date? {
        let day = LedgerDates.calendar.startOfDay(for: date)
        if dates.contains(day) { return day }
        return fallback(for: day, surviving: dates)
    }

    /// Resolves a range end date to the latest journal day on or before it,
    /// falling back to the oldest journal day when all entries are later.
    static func targetOnOrBefore(for date: Date, in dates: [Date]) -> Date? {
        let day = LedgerDates.calendar.startOfDay(for: date)
        var latestOnOrBefore: Date?
        var oldest: Date?
        for candidate in dates {
            if candidate <= day, latestOnOrBefore.map({ candidate > $0 }) ?? true {
                latestOnOrBefore = candidate
            }
            if oldest.map({ candidate < $0 }) ?? true {
                oldest = candidate
            }
        }
        return latestOnOrBefore ?? oldest
    }
}

/// Splits a multi-currency list for compact rows without ever replacing a single item with "+1 more".
struct LedgerAmountPreview: Equatable, Sendable {
    var visible: [LedgerAmount]
    var hiddenCount: Int

    var isTruncated: Bool { hiddenCount > 0 }

    static func make(from items: [LedgerAmount], maxLines: Int) -> Self {
        let limit = max(2, maxLines)
        guard items.count > limit else {
            return Self(visible: items, hiddenCount: 0)
        }
        let shown = limit - 1
        return Self(visible: Array(items.prefix(shown)), hiddenCount: items.count - shown)
    }
}

/// Flattens an account tree for overview tables, collapsing single-child chains
/// beneath the section root into a single breadcrumb row when the parent has no
/// direct balance or gain of its own.
struct LedgerAccountTableRow: Identifiable, Sendable {
    var node: LedgerAccountRow
    var depth: Int
    var segments: [String]
    var collapsedPaths: [String]

    var id: String { node.path }
    var label: String { segments.joined(separator: " › ") }
}

enum LedgerAccountTableRows {
    static func make(
        root: LedgerAccountRow,
        defaults: Set<String>,
        overrides: [String: Bool]
    ) -> [LedgerAccountTableRow] {
        var rows: [LedgerAccountTableRow] = []

        func collapse(_ node: LedgerAccountRow) -> (node: LedgerAccountRow, segments: [String], paths: [String]) {
            var current = node
            var segments = [node.label]
            var paths = [node.path]
            while current.children.count == 1,
                  let onlyChild = current.children.first,
                  !current.hasDirectActivity,
                  current.totals == onlyChild.totals,
                  current.gains == onlyChild.gains {
                current = onlyChild
                segments.append(onlyChild.label)
                paths.append(onlyChild.path)
            }
            return (current, segments, paths)
        }

        func append(_ node: LedgerAccountRow, depth: Int) {
            let resolved: (node: LedgerAccountRow, segments: [String], paths: [String]) =
                depth == 0 ? (node, [node.label], [node.path]) : collapse(node)
            let row = LedgerAccountTableRow(
                node: resolved.node,
                depth: depth,
                segments: resolved.segments,
                collapsedPaths: resolved.paths
            )
            rows.append(row)
            if !isCollapsed(row, defaults: defaults, overrides: overrides) {
                for child in resolved.node.children {
                    append(child, depth: depth + 1)
                }
            }
        }

        append(root, depth: 0)
        return rows
    }

    static func isCollapsed(
        _ row: LedgerAccountTableRow,
        defaults: Set<String>,
        overrides: [String: Bool]
    ) -> Bool {
        for path in row.collapsedPaths.reversed() {
            if let override = overrides[path] { return override }
        }
        return row.collapsedPaths.contains { defaults.contains($0) }
    }
}

/// Resolves which currencies a Balance Sheet chart plots, supporting smart defaults
/// (multi-line in Units, all cash currencies in Cost/Market, target currency in CAD/USD)
/// and user-selected subsets.
enum StatementCurrencySelection {
    static let defaultUnitsLimit = 5

    static func defaultSelection(
        codes: [String],
        mode: LedgerValueMode,
        points: [LedgerChartPoint],
        limit: Int = defaultUnitsLimit
    ) -> [String] {
        guard !codes.isEmpty else { return [] }
        switch mode {
        case .cad, .usd:
            return [codes[0]]
        case .cost, .market:
            let cash = codes.filter { LedgerFormat.isMoney($0) }
            return cash.isEmpty ? [codes[0]] : cash
        case .units:
            break
        }
        let cap = max(1, limit)
        guard codes.count > cap else { return codes }

        let latest = points.last?.netWorth.values ?? [:]
        var peak: [String: Decimal] = [:]
        for point in points {
            for (code, value) in point.netWorth.values {
                let magnitude = abs(value)
                if magnitude > (peak[code] ?? 0) { peak[code] = magnitude }
            }
        }

        let ranked = codes.enumerated().sorted { a, b in
            let aVal = abs(latest[a.element] ?? 0)
            let bVal = abs(latest[b.element] ?? 0)
            let aActive = aVal > 0
            let bActive = bVal > 0
            if aActive != bActive { return aActive }

            let aMoney = LedgerFormat.isMoney(a.element)
            let bMoney = LedgerFormat.isMoney(b.element)
            if aMoney != bMoney { return aMoney }

            if aVal != bVal { return aVal > bVal }
            let aPeak = peak[a.element] ?? 0
            let bPeak = peak[b.element] ?? 0
            if aPeak != bPeak { return aPeak > bPeak }
            return a.offset < b.offset
        }

        let chosen = Set(ranked.prefix(cap).map(\.element))
        return codes.filter { chosen.contains($0) }
    }

    static func resolved(
        codes: [String],
        selected: Set<String>?,
        mode: LedgerValueMode,
        points: [LedgerChartPoint],
        limit: Int = defaultUnitsLimit
    ) -> [String] {
        if let selected {
            let valid = codes.filter { selected.contains($0) }
            if !valid.isEmpty { return valid }
        }
        return defaultSelection(codes: codes, mode: mode, points: points, limit: limit)
    }

    static func pickerLabel(active: [String], total: Int) -> String {
        switch active.count {
        case 0:
            return "Currencies"
        case 1:
            return active[0]
        case 2:
            return "\(active[0]), \(active[1])"
        default:
            return active.count == total ? "All (\(total))" : "\(active.count) of \(total)"
        }
    }
}

/// Compact double-entry presentation of a transaction: one unsigned magnitude and directional legs.
struct LedgerTransactionSummary: Equatable, Sendable {
    struct Leg: Equatable, Sendable {
        enum Direction: Equatable, Sendable {
            case up, down, neutral

            var arrow: String {
                switch self {
                case .up: "↑"
                case .down: "↓"
                case .neutral: "·"
                }
            }
        }

        var account: String
        var directions: [Direction]

        var arrows: String { directions.map(\.arrow).joined() }
    }

    var magnitude: LedgerAmount?
    var legs: [Leg]

    static func make(for transaction: LedgerTransaction, preferredCurrency: String? = nil) -> Self {
        var accountOrder: [String] = []
        var grouped: [String: (up: Int, down: Int, neutral: Int)] = [:]

        var positive: [String: Decimal] = [:]
        var negative: [String: Decimal] = [:]
        var zeroCurrency: String?

        for posting in transaction.postings {
            let direction = Self.direction(of: posting)
            if grouped[posting.account] == nil {
                accountOrder.append(posting.account)
                grouped[posting.account] = (0, 0, 0)
            }
            switch direction {
            case .up: grouped[posting.account]!.up += 1
            case .down: grouped[posting.account]!.down += 1
            case .neutral: grouped[posting.account]!.neutral += 1
            }

            let weights = posting.weights.isEmpty ? (posting.units.map { [$0] } ?? []) : posting.weights
            for weight in weights {
                if weight.number > 0 {
                    positive[weight.currency, default: 0] += weight.number
                } else if weight.number < 0 {
                    negative[weight.currency, default: 0] += abs(weight.number)
                } else if zeroCurrency == nil {
                    zeroCurrency = weight.currency
                }
            }
        }

        var upOnly: [Leg] = []
        var mixed: [Leg] = []
        var downOnly: [Leg] = []
        var neutralOnly: [Leg] = []

        for account in accountOrder {
            guard let counts = grouped[account] else { continue }
            let directions = Array(repeating: Leg.Direction.up, count: counts.up)
                + Array(repeating: Leg.Direction.down, count: counts.down)
                + Array(repeating: Leg.Direction.neutral, count: counts.neutral)
            let leg = Leg(account: account, directions: directions)
            if counts.up > 0 && counts.down == 0 { upOnly.append(leg) }
            else if counts.up > 0 && counts.down > 0 { mixed.append(leg) }
            else if counts.down > 0 { downOnly.append(leg) }
            else { neutralOnly.append(leg) }
        }

        let currencies = Set(positive.keys).union(negative.keys)
        var magnitudes: [(currency: String, number: Decimal)] = currencies.map { code in
            (code, max(positive[code, default: 0], negative[code, default: 0]))
        }.filter { $0.number > 0 }

        magnitudes.sort { a, b in
            if let preferredCurrency {
                if a.currency == preferredCurrency { return b.currency != preferredCurrency }
                if b.currency == preferredCurrency { return false }
            }
            let aMoney = LedgerFormat.isMoney(a.currency)
            let bMoney = LedgerFormat.isMoney(b.currency)
            if aMoney != bMoney { return aMoney }
            if a.number != b.number { return a.number > b.number }
            return a.currency < b.currency
        }

        let magnitude: LedgerAmount?
        if let top = magnitudes.first {
            magnitude = LedgerAmount(number: top.number, currency: top.currency)
        } else if let zeroCurrency {
            magnitude = LedgerAmount(number: 0, currency: zeroCurrency)
        } else {
            magnitude = nil
        }

        return Self(magnitude: magnitude, legs: upOnly + mixed + downOnly + neutralOnly)
    }

    private static func direction(of posting: LedgerPosting) -> Leg.Direction {
        if let units = posting.units {
            if units.number > 0 { return .up }
            if units.number < 0 { return .down }
            return .neutral
        }
        let sum = posting.positions.reduce(Decimal.zero) { $0 + $1.units.number }
        if sum > 0 { return .up }
        if sum < 0 { return .down }
        return .neutral
    }
}

/// Computes a tight vertical domain and clean interior grid ticks so chart data fills the plot height.
struct StatementChartScale: Equatable, Sendable {
    var domain: ClosedRange<Double>
    var ticks: [Double]

    static func make(values: [Double], balance: Bool) -> Self {
        let finite = values.filter(\.isFinite)
        guard let dataMin = finite.min(), let dataMax = finite.max() else {
            return Self(domain: 0...1, ticks: [0, 0.5, 1])
        }

        let lo: Double
        let hi: Double
        if dataMin == dataMax {
            if dataMin == 0 {
                return Self(domain: 0...1, ticks: [0, 0.5, 1])
            }
            let pad = abs(dataMin) * 0.05
            lo = balance && dataMin > 0 ? max(0, dataMin - pad) : dataMin - pad
            hi = dataMax + pad
        } else if balance {
            let span = dataMax - dataMin
            let pad = span * 0.07
            lo = dataMin >= 0 ? max(0, dataMin - pad) : dataMin - pad
            hi = dataMax + pad
        } else {
            let rawMin = min(0, dataMin)
            let rawMax = max(0, dataMax)
            let span = max(rawMax - rawMin, 1e-9)
            lo = rawMin < 0 ? rawMin - span * 0.05 : 0
            hi = rawMax > 0 ? rawMax + span * 0.05 : 0
        }

        let domain = lo...hi
        let ticks = chooseTicks(lo: lo, hi: hi, includeZero: !balance)
        return Self(domain: domain, ticks: ticks)
    }

    private static func chooseTicks(lo: Double, hi: Double, includeZero: Bool) -> [Double] {
        let span = hi - lo
        guard span.isFinite, span > 0 else { return [lo, hi] }
        let basePower = floor(log10(span / 3.0))
        let primaryMultipliers = [1.0, 2.0, 2.5, 5.0]
        let fallbackMultipliers = [4.0]

        func ticksFor(unit: Double) -> [Double] {
            guard unit.isFinite, unit > 0 else { return [] }
            let eps = unit * 1e-9
            let start = ceil((lo - eps) / unit)
            let end = floor((hi + eps) / unit)
            guard end >= start, end - start <= 12 else { return [] }
            return (Int(start)...Int(end)).map { value in
                let raw = Double(value) * unit
                return abs(raw) < eps ? 0 : raw
            }
        }

        func best(multipliers: [Double], targetRange: ClosedRange<Int>) -> [Double]? {
            var candidates: [[Double]] = []
            for pOffset in -1...1 {
                let scale = pow(10.0, basePower + Double(pOffset))
                for m in multipliers {
                    let result = ticksFor(unit: m * scale)
                    if targetRange.contains(result.count), !includeZero || result.contains(0) {
                        candidates.append(result)
                    }
                }
            }
            return candidates.min { a, b in
                let aCoverage = (a.last! - a.first!) / span
                let bCoverage = (b.last! - b.first!) / span
                if abs(aCoverage - bCoverage) > 0.05 { return aCoverage > bCoverage }
                return a.count < b.count
            }
        }

        if let preferred = best(multipliers: primaryMultipliers, targetRange: 3...4) { return preferred }
        if let secondary = best(multipliers: fallbackMultipliers, targetRange: 3...4) { return secondary }
        if let wider = best(multipliers: primaryMultipliers + fallbackMultipliers, targetRange: 2...5) { return wider }
        return includeZero && lo < 0 && hi > 0 ? [lo, 0, hi] : [lo, hi]
    }
}

/// Picks dense, compact X-axis labels adapted to days, months, or years.
enum StatementChartXAxis {
    struct Tick: Equatable, Sendable {
        var index: Int
        var label: String
    }

    static func make(dates: [Date], cadence: LedgerChartCadence, sparse: Bool = false) -> [Tick] {
        guard !dates.isEmpty else { return [] }
        let cal = LedgerDates.calendar
        if dates.count == 1 {
            return [Tick(index: 0, label: singleLabel(dates[0], cadence: cadence))]
        }
        if sparse {
            let last = dates.count - 1
            let indices = Array(Set([0, last / 2, last])).sorted()
            let crossesYears = !cal.isDate(dates[0], equalTo: dates[last], toGranularity: .year)
            return indices.map { i in
                let d = dates[i]
                let text = cadence == .daily
                    ? d.formatted(.dateTime.month(.abbreviated).day())
                    : d.formatted(crossesYears ? .dateTime.month(.abbreviated).year(.twoDigits) : .dateTime.month(.abbreviated))
                return Tick(index: i, label: text)
            }
        }
        switch cadence {
        case .monthly:
            return monthlyTicks(dates: dates, cal: cal)
        case .daily:
            return dailyTicks(dates: dates, cal: cal)
        }
    }

    private static func singleLabel(_ date: Date, cadence: LedgerChartCadence) -> String {
        cadence == .daily
            ? date.formatted(.dateTime.month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).year())
    }

    private static func monthlyTicks(dates: [Date], cal: Calendar) -> [Tick] {
        let count = dates.count
        let crossesYears = !cal.isDate(dates[0], equalTo: dates[count - 1], toGranularity: .year)

        // Up to a year: label every month cleanly (Jan, Feb, Mar, ...).
        if count <= 12 {
            return dates.enumerated().map { index, date in
                let month = cal.component(.month, from: date)
                let label: String
                if crossesYears && month == 1 && index > 0 {
                    label = shortYear(date, cal: cal)
                } else {
                    label = shortMonth(date)
                }
                return Tick(index: index, label: label)
            }
        }

        // 13–24 months: label quarters with year at January.
        if count <= 24 {
            var ticks: [Tick] = []
            for (index, date) in dates.enumerated() {
                let month = cal.component(.month, from: date)
                if month == 1 {
                    ticks.append(Tick(index: index, label: fullYear(date, cal: cal)))
                } else if month == 4 || month == 7 || month == 10 {
                    ticks.append(Tick(index: index, label: shortMonth(date)))
                }
            }
            return ticks.isEmpty ? fallbackTicks(dates: dates, cadence: .monthly) : ticks
        }

        // Multi-year (> 24 months): label years (plus Jul midpoints when <= 4 years).
        var yearIndices: [(index: Int, year: Int)] = []
        var lastYear: Int?
        for (index, date) in dates.enumerated() {
            let year = cal.component(.year, from: date)
            let month = cal.component(.month, from: date)
            if year != lastYear {
                if month == 1 || index == 0 {
                    yearIndices.append((index, year))
                }
                lastYear = year
            }
        }

        // If starting late in a year, drop the leading partial year if it crowds the first January.
        if yearIndices.count >= 2 && yearIndices[1].index - yearIndices[0].index < max(3, count / 10) {
            yearIndices.removeFirst()
        }

        if yearIndices.count <= 4 {
            var ticks: [Tick] = []
            for (index, date) in dates.enumerated() {
                let month = cal.component(.month, from: date)
                if month == 1 {
                    ticks.append(Tick(index: index, label: fullYear(date, cal: cal)))
                } else if month == 7 {
                    ticks.append(Tick(index: index, label: shortMonth(date)))
                }
            }
            return ticks.isEmpty ? fallbackTicks(dates: dates, cadence: .monthly) : ticks
        }

        let maxLabels = 7
        let strideStep = max(1, Int(ceil(Double(yearIndices.count) / Double(maxLabels))))
        let compactYear = yearIndices.count > 6 && strideStep == 1
        return stride(from: 0, to: yearIndices.count, by: strideStep).map { offset in
            let item = yearIndices[offset]
            let label = compactYear ? "'\(String(format: "%02d", item.year % 100))" : "\(item.year)"
            return Tick(index: item.index, label: label)
        }
    }

    private static func dailyTicks(dates: [Date], cal: Calendar) -> [Tick] {
        let count = dates.count

        // Up to 2 weeks: every day (<= 7) or every 2nd day.
        if count <= 14 {
            let step = count <= 7 ? 1 : 2
            var ticks: [Tick] = []
            var shownMonth: Int?
            for index in stride(from: 0, to: count, by: step) {
                let date = dates[index]
                let month = cal.component(.month, from: date)
                let day = cal.component(.day, from: date)
                let label = (shownMonth == nil || month != shownMonth) ? "\(shortMonth(date)) \(day)" : "\(day)"
                shownMonth = month
                ticks.append(Tick(index: index, label: label))
            }
            return ticks
        }

        // 15–35 days (e.g. This month / Last month): calendar 1, 5, 10, 15, 20, 25, 30.
        if count <= 35 {
            let milestones: Set<Int> = [1, 5, 10, 15, 20, 25, 30]
            var ticks: [Tick] = []
            var shownMonth: Int?
            for (index, date) in dates.enumerated() {
                let day = cal.component(.day, from: date)
                let month = cal.component(.month, from: date)
                guard milestones.contains(day) || (index == 0 && day <= 3) else { continue }
                if let prev = ticks.last, index - prev.index < 3 { continue }
                let label = (shownMonth == nil || month != shownMonth) ? "\(shortMonth(date)) \(day)" : "\(day)"
                shownMonth = month
                ticks.append(Tick(index: index, label: label))
            }
            return ticks.count >= 3 ? ticks : fallbackTicks(dates: dates, cadence: .daily)
        }

        // > 35 days (e.g. Last 3 months): month boundaries + mid-month 15th.
        var monthTicks: [Tick] = []
        var detailedTicks: [Tick] = []
        for (index, date) in dates.enumerated() {
            let day = cal.component(.day, from: date)
            if day == 1 {
                let tick = Tick(index: index, label: shortMonth(date))
                monthTicks.append(tick)
                detailedTicks.append(tick)
            } else if day == 15 {
                detailedTicks.append(Tick(index: index, label: "15"))
            }
        }
        if detailedTicks.count >= 4 && detailedTicks.count <= 8 {
            return detailedTicks
        }
        if monthTicks.count >= 2 && monthTicks.count <= 8 {
            return monthTicks
        }
        return fallbackTicks(dates: dates, cadence: .daily)
    }

    private static func fallbackTicks(dates: [Date], cadence: LedgerChartCadence) -> [Tick] {
        let count = dates.count
        let target = min(count, 6)
        guard target > 1 else { return [Tick(index: 0, label: singleLabel(dates[0], cadence: cadence))] }
        var indices: [Int] = []
        for i in 0..<target {
            let idx = Int((Double(i) * Double(count - 1) / Double(target - 1)).rounded())
            if indices.last != idx { indices.append(idx) }
        }
        return indices.map { idx in
            let d = dates[idx]
            let label = cadence == .daily
                ? d.formatted(.dateTime.month(.abbreviated).day())
                : d.formatted(.dateTime.month(.abbreviated))
            return Tick(index: idx, label: label)
        }
    }

    private static func shortMonth(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated))
    }

    private static func fullYear(_ date: Date, cal: Calendar) -> String {
        "\(cal.component(.year, from: date))"
    }

    private static func shortYear(_ date: Date, cal: Calendar) -> String {
        "'\(String(format: "%02d", cal.component(.year, from: date) % 100))"
    }
}

/// Determines how many chart points should be plotted for a balance series so an
/// incomplete period stops on today instead of flatlining to the right edge.
enum StatementChartCutoff {
    static func plottedCount(
        dates: [Date],
        cadence: LedgerChartCadence,
        periodStart: Date?,
        today: Date
    ) -> Int {
        guard !dates.isEmpty else { return 0 }
        let cal = LedgerDates.calendar
        let cutoff = cal.startOfDay(for: today)
        let effectiveStart = periodStart.map { cal.startOfDay(for: $0) }
        var count = 0
        for (index, date) in dates.enumerated() {
            let bucketStart: Date
            switch cadence {
            case .daily:
                bucketStart = cal.startOfDay(for: date)
            case .monthly:
                let monthStart = cal.dateInterval(of: .month, for: date)?.start ?? cal.startOfDay(for: date)
                bucketStart = index == 0 ? max(monthStart, effectiveStart ?? monthStart) : monthStart
            }
            if bucketStart <= cutoff {
                count = index + 1
            } else {
                break
            }
        }
        return count
    }
}

/// Resolves two-finger chart range selections and computes their balance delta or flow totals.
enum StatementChartRange {
    struct BalanceDelta: Equatable, Sendable {
        var start: Decimal
        var end: Decimal
        var delta: Decimal
        var percent: Double?
    }

    struct FlowSummary: Equatable, Sendable {
        var income: Decimal
        var expenses: Decimal
        var net: Decimal
    }

    static func resolve(first: Double, second: Double, count: Int) -> ClosedRange<Int>? {
        guard count >= 2, first.isFinite, second.isFinite else { return nil }
        let a = min(max(0, Int(first.rounded())), count - 1)
        let b = min(max(0, Int(second.rounded())), count - 1)
        return min(a, b)...max(a, b)
    }

    static func balanceDelta(
        points: [LedgerChartPoint],
        range: ClosedRange<Int>,
        currency: String
    ) -> BalanceDelta? {
        guard points.indices.contains(range.lowerBound),
              points.indices.contains(range.upperBound) else { return nil }
        let start = points[range.lowerBound].netWorth.values[currency] ?? 0
        let end = points[range.upperBound].netWorth.values[currency] ?? 0
        let delta = end - start
        let rawPercent: Double?
        if start > 0 {
            let ratio = NSDecimalNumber(decimal: delta / start).doubleValue
            rawPercent = ratio.isFinite ? ratio : nil
        } else {
            rawPercent = nil
        }
        return BalanceDelta(start: start, end: end, delta: delta, percent: rawPercent)
    }

    static func flowSummary(
        points: [LedgerChartPoint],
        range: ClosedRange<Int>,
        currency: String
    ) -> FlowSummary? {
        guard points.indices.contains(range.lowerBound),
              points.indices.contains(range.upperBound) else { return nil }
        var income = Decimal.zero
        var expenses = Decimal.zero
        for index in range {
            let point = points[index]
            income -= point.income.values[currency] ?? 0
            expenses += point.expenses.values[currency] ?? 0
        }
        return FlowSummary(income: income, expenses: expenses, net: income - expenses)
    }
}

/// Resolves the ordered, deduplicated accounts a user can jump to from a transaction row.
enum LedgerRegisterJumpTargets {
    static func accounts(for transaction: LedgerTransaction, currentAccount: String?) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for posting in transaction.postings {
            let account = posting.account
            if account == currentAccount { continue }
            if seen.insert(account).inserted {
                result.append(account)
            }
        }
        return result
    }
}
