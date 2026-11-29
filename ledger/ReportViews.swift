import SwiftUI
import Charts

struct StatementSummary: View {
    var report: LedgerReport
    var balance: Bool
    var period: LedgerPeriod
    var mode: LedgerValueMode
    @Binding var selectedCurrency: String?
    @ScaledMetric(relativeTo: .largeTitle) private var totalSize = 44.0

    var body: some View {
        let codes = report.currencies(balance: balance, target: mode.currency)
        let currency = selectedCurrency.flatMap { codes.contains($0) ? $0 : nil } ?? codes.first ?? report.preferredCurrency
        let amount = (balance ? report.netWorth : report.netIncome).values[currency, default: 0]
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    interval.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) { heading; interval }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    total(amount, currency: currency, showCode: codes.count == 1).fixedSize()
                    if codes.count > 1 { currencyPicker(codes, currency: currency).fixedSize() }
                }
                VStack(alignment: .leading, spacing: 0) {
                    total(amount, currency: currency, showCode: codes.count == 1)
                    if codes.count > 1 { currencyPicker(codes, currency: currency) }
                }
            }
            StatementPlot(points: report.points, cadence: report.chartCadence, balance: balance, currency: currency)
                .padding(.top, 4)
            if !balance {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { incomeKey.fixedSize(); expenseKey.fixedSize() }
                    VStack(alignment: .leading, spacing: 4) { incomeKey; expenseKey }
                }
                .accessibilityHidden(true)
            } else if let comparison = report.comparison {
                LedgerRule().padding(.top, 4)
                if let issue = comparison.issue {
                    Label(issue, systemImage: "info.circle")
                        .font(.caption).foregroundStyle(LedgerStyle.clay)
                } else {
                    let gainCurrency = comparison.basis == .acb ? "CAD" : currency
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 24) {
                            gain("Unrealized", values: comparison.unrealized, currency: gainCurrency).fixedSize()
                            gain("Realized", values: comparison.realized, currency: gainCurrency).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            gain("Unrealized", values: comparison.unrealized, currency: gainCurrency)
                            gain("Realized", values: comparison.realized, currency: gainCurrency)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private var heading: some View {
        Text(balance ? "Net worth" : "Net income")
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private var interval: some View {
        Text(balance ? "As of \(period.end.ledgerDayLabel)" : period.activityLabel)
            .font(.caption).foregroundStyle(LedgerStyle.muted)
    }

    private func total(_ amount: Decimal, currency: String, showCode: Bool) -> some View {
        LedgerAmountText(amount: .init(number: amount, currency: currency), showCode: showCode, signed: !balance,
                         font: .system(size: totalSize, weight: .medium))
    }

    private func currencyPicker(_ codes: [String], currency: String) -> some View {
        Menu {
            ForEach(codes, id: \.self) { code in
                Button { selectedCurrency = code } label: {
                    if code == currency { Label(code, systemImage: "checkmark") }
                    else { Text(verbatim: code) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: currency).font(.caption.monospaced().weight(.medium))
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .foregroundStyle(LedgerStyle.accent)
            .padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .ledgerInlineMenu()
        .accessibilityLabel("Chart currency: \(currency)")
    }

    private func gain(_ title: String, values: LedgerTotals, currency: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(LedgerStyle.muted)
            if let number = values.values[currency] {
                LedgerAmountText(amount: .init(number: number, currency: currency), signed: true,
                                 tint: number < 0 ? LedgerStyle.clay : LedgerStyle.accent)
            } else {
                Text("—").font(.footnote).foregroundStyle(LedgerStyle.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var incomeKey: some View { key("Income", color: LedgerStyle.plotIncome) }
    private var expenseKey: some View { key("Expenses", color: LedgerStyle.plotExpenses) }

    private func key(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 8, height: 8)
            Text(title).font(.caption2).foregroundStyle(LedgerStyle.muted)
        }
    }
}

private struct StatementPlot: View {
    struct Sample: Identifiable {
        let id: Int
        var date: Date
        var income: Double
        var expenses: Double
        var worth: Double
    }

    var points: [LedgerChartPoint]
    var cadence: LedgerChartCadence
    var balance: Bool
    var currency: String
    @ScaledMetric(relativeTo: .caption2) private var height = 96.0
    @Environment(\.dynamicTypeSize) private var typeSize

    private var samples: [Sample] {
        points.enumerated().map { i, point in
            // Plot the contribution to net income: income increases it, expenses decrease it.
            Sample(id: i, date: point.date,
                   income: NSDecimalNumber(decimal: -(point.income.values[currency] ?? 0)).doubleValue,
                   expenses: NSDecimalNumber(decimal: -(point.expenses.values[currency] ?? 0)).doubleValue,
                   worth: NSDecimalNumber(decimal: point.netWorth.values[currency] ?? 0).doubleValue)
        }
    }

    var body: some View {
        let samples = samples
        let ys = balance ? samples.map(\.worth) : samples.flatMap { [$0.income, $0.expenses, 0] }
        let ticks = Self.grid(for: ys, balance: balance)
        let bounds = (ticks.first ?? 0)...(ticks.last ?? 1)
        let last = max(0, samples.count - 1)
        let labelIndices = typeSize.isAccessibilitySize ? [0, last] : [0, last / 2, last]
        let xLabels = Array(Set(labelIndices)).sorted().map(Double.init)
        let unit = cadence == .daily ? "Day" : "Month"
        // Keep bars inside their own slot at any density, without oversized bars in sparse views.
        let halfWidth = min(0.36, 0.035 * Double(samples.count))
        let crossesYears = if let first = points.first?.date, let last = points.last?.date {
            !LedgerDates.calendar.isDate(first, equalTo: last, toGranularity: .year)
        } else { false }
        Chart(samples) { point in
            let x = Double(point.id)
            let date = point.date.formatted(cadence == .daily ? .dateTime.month(.wide).day().year() : .dateTime.month(.wide).year())
            if balance {
                AreaMark(x: .value(unit, x), yStart: .value("Lower bound", bounds.lowerBound), yEnd: .value("Net worth", point.worth))
                    .foregroundStyle(LedgerStyle.plotIncome.opacity(0.12))
                    .accessibilityHidden(true)
                LineMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                    .foregroundStyle(LedgerStyle.plotIncome).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .accessibilityLabel(date)
                if point.id == last {
                    PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                        .foregroundStyle(LedgerStyle.plotIncome).symbolSize(29)
                        .accessibilityHidden(true)
                }
            } else {
                flowBars(point, x: x, halfWidth: halfWidth, unit: unit, date: date)
            }
        }
        .accessibilityLabel(balance ? "Net worth over time" : cadence == .daily ? "Income and expenses by day" : "Income and expenses by month")
        .chartXScale(domain: -0.5...(Double(last) + 0.5))
        .chartYScale(domain: bounds)
        .chartXAxis {
            AxisMarks(values: xLabels) { value in
                let index = value.as(Double.self).map(Int.init)
                AxisValueLabel(centered: false, anchor: last == 0 ? .center : index == last ? .trailing : index == 0 ? .leading : .center) {
                    if let i = index, samples.indices.contains(i) {
                        Text(dateLabel(samples[i].date, crossesYears: crossesYears))
                            .font(.caption2).foregroundStyle(LedgerStyle.muted)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks) { value in
                let isZero = value.as(Double.self) == 0
                AxisGridLine(stroke: StrokeStyle(lineWidth: isZero ? 1 : 0.7, dash: isZero ? [] : [2, 3]))
                    .foregroundStyle(isZero ? LedgerStyle.faint : LedgerStyle.line)
                AxisValueLabel {
                    if let n = value.as(Double.self) {
                        Text(n.formatted(.number.notation(.compactName).precision(.fractionLength(0...2))))
                            .font(.caption2.monospacedDigit()).foregroundStyle(LedgerStyle.muted)
                            .padding(.trailing, 4)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: height)
    }

    @ChartContentBuilder
    private func flowBars(_ point: Sample, x: Double, halfWidth: Double, unit: String, date: String) -> some ChartContent {
        // Share one column across zero. Split it only when a refund or reversal would hide a bar.
        let sameSide = (point.income > 0 && point.expenses > 0) || (point.income < 0 && point.expenses < 0)
        let innerEdge = sameSide ? halfWidth * 0.1 : -halfWidth
        flowBar("Income", amount: point.income, from: x - halfWidth, to: x - innerEdge,
                unit: unit, date: date, color: LedgerStyle.plotIncome)
        flowBar("Expenses", amount: point.expenses, from: x + innerEdge, to: x + halfWidth,
                unit: unit, date: date, color: LedgerStyle.plotExpenses)
    }

    private func flowBar(_ title: String, amount: Double, from: Double, to: Double,
                         unit: String, date: String, color: Color) -> some ChartContent {
        RectangleMark(xStart: .value(unit, from), xEnd: .value(unit, to),
                      yStart: .value(title, min(0, amount)), yEnd: .value(title, max(0, amount)))
            .foregroundStyle(color)
            .accessibilityLabel("\(title), \(date)")
            .accessibilityValue(amount.formatted(.currency(code: currency)))
    }

    private func dateLabel(_ date: Date, crossesYears: Bool) -> String {
        let format = Date.FormatStyle().month(.abbreviated)
        if cadence == .daily { return date.formatted(format.day()) }
        return date.formatted(crossesYears ? format.year(.twoDigits) : format)
    }

    private static func grid(for values: [Double], balance: Bool) -> [Double] {
        var minY = values.min() ?? 0
        var maxY = values.max() ?? 0
        guard minY.isFinite && maxY.isFinite else { return [0, 1] }
        if minY == maxY {
            if minY == 0 { return [0, 0.5, 1] }
            let delta = abs(minY) * 0.025
            minY -= delta
            maxY += delta
        } else if balance {
            let delta = (maxY - minY) * 0.10
            minY -= delta
            maxY += delta
        }
        let raw = (maxY - minY) / 2.4
        let scale = pow(10, floor(log10(raw)))
        let unit = ([1.0, 2, 2.5, 5, 10].first { $0 >= raw / scale } ?? 10) * scale
        guard unit.isFinite && unit > 0 else { return [0, 1] }
        let start = floor(minY / unit)
        let end = ceil(maxY / unit)
        guard end > start else { return [minY, maxY] }
        return (0...Int(end - start)).map { (start + Double($0)) * unit }
    }
}

struct AccountTable: View {
    var root: LedgerAccountRow
    var preferred: String
    var defaults: Set<String>
    @Binding var overrides: [String: Bool]
    var openAccount: (String) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private func collapsed(_ path: String) -> Bool { overrides[path] ?? defaults.contains(path) }

    var body: some View {
        let rows = visibleRows
        let multi = root.currencies.count > 1
        let currency = root.currencies.count == 1 ? root.currencies.first : preferred
        ForEach(rows, id: \.node.path) { row in
            let isRoot = row.depth == 0
            let indent = CGFloat(min(4, row.depth)) * (typeSize.isAccessibilitySize ? 4 : 10)
            VStack(spacing: 0) {
                LedgerRule().padding(.leading, isRoot ? 0 : 44 + indent)
                HStack(spacing: 0) {
                    disclosure(row.node)
                    Button { openAccount(row.node.path) } label: {
                        AccountTableLabel(node: row.node, isRoot: isRoot, preferred: currency, showCode: multi || isRoot)
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityAddTraits(isRoot ? .isHeader : [])
                    .accessibilityHint("View account totals and activity")
                }
                .padding(.leading, indent)
            }
            .padding(.top, isRoot ? 8 : 0)
        }
    }

    @ViewBuilder private func disclosure(_ node: LedgerAccountRow) -> some View {
        if node.children.isEmpty {
            Color.clear.frame(width: 44, height: 1).accessibilityHidden(true)
        } else {
            let isClosed = collapsed(node.path)
            Button { overrides[node.path] = !isClosed } label: {
                Image(systemName: isClosed ? "chevron.right" : "chevron.down")
                    .font(.caption.weight(.semibold)).foregroundStyle(LedgerStyle.accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LedgerPress())
            .accessibilityLabel("\(isClosed ? "Expand" : "Collapse") \(node.label)")
            .accessibilityValue(isClosed ? "Collapsed" : "Expanded")
        }
    }

    private var visibleRows: [(node: LedgerAccountRow, depth: Int)] {
        var rows: [(LedgerAccountRow, Int)] = []
        func append(_ node: LedgerAccountRow, depth: Int) {
            rows.append((node, depth))
            if !collapsed(node.path) { for child in node.children { append(child, depth: depth + 1) } }
        }
        append(root, depth: 0)
        return rows
    }
}

private struct AccountTableLabel: View {
    let node: LedgerAccountRow
    let isRoot: Bool
    let preferred: String?
    let showCode: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .trailing, spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize, node.totals.values.count <= 1 {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            name.fixedSize()
                            Spacer(minLength: 0)
                            amounts.fixedSize()
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        name
                        amounts.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                ForEach(node.gains.amounts(preferred: preferred), id: \.currency) { gain in
                    LedgerGainText(gain: gain, showCode: showCode || node.gains.values.count > 1)
                }
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold)).foregroundStyle(LedgerStyle.faint)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var name: some View {
        Text(verbatim: node.label)
            .font(isRoot ? .headline : .subheadline.weight(node.children.isEmpty ? .regular : .semibold))
            .foregroundStyle(LedgerStyle.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var amounts: some View {
        LedgerAmounts(totals: node.totals, preferred: preferred, showCode: showCode, prominent: isRoot)
    }
}

private struct LedgerGainText: View {
    var gain: LedgerAmount
    var showCode = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("Δ").font(.caption.weight(.medium)).foregroundStyle(LedgerStyle.faint).accessibilityHidden(true)
            LedgerAmountText(amount: gain, showCode: showCode, signed: true,
                             tint: gain.number < 0 ? LedgerStyle.clay : LedgerStyle.accent, quiet: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Unrealized gain or loss")
    }
}

struct AccountSummary: View {
    var row: LedgerAccountRow?
    var balance: Bool
    var period: LedgerPeriod
    var preferred: String
    @ScaledMetric(relativeTo: .title) private var totalSize = 33.0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LedgerRule().padding(.bottom, 4)
            Text(balance ? "Balance" : "Period total").font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(balance ? "As of \(period.end.ledgerDayLabel)" : period.activityLabel)
                .font(.subheadline).foregroundStyle(LedgerStyle.muted)
            if let row {
                let values = row.totals.amounts(preferred: preferred)
                let zeroCurrency = row.currencies.count == 1 ? row.currencies.first ?? preferred : preferred
                ForEach(values.isEmpty ? [.init(number: 0, currency: zeroCurrency)] : values, id: \.currency) { value in
                    LedgerAmountText(amount: value, font: .system(size: totalSize, weight: .medium))
                }
                ForEach(row.gains.amounts(preferred: preferred), id: \.currency) { gain in
                    LedgerGainText(gain: gain)
                }
            } else {
                Text("No total for this account in the report.").font(.subheadline).foregroundStyle(LedgerStyle.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
