import SwiftUI
import Charts

struct StatementSummary: View {
    var report: LedgerReport
    var balance: Bool
    var period: LedgerPeriod
    var mode: LedgerValueMode
    @Binding var selectedCurrency: String?
    @State private var scrubbedIndex: Int?

    var body: some View {
        let codes = report.currencies(balance: balance, target: mode.currency)
        let currency = selectedCurrency.flatMap { codes.contains($0) ? $0 : nil } ?? codes.first ?? report.preferredCurrency
        let activeIndex = scrubbedIndex.flatMap { report.points.indices.contains($0) ? $0 : nil }

        VStack(alignment: .leading, spacing: 7) {
            if balance {
                balanceHeader(currency: currency, codes: codes, activeIndex: activeIndex)
            } else {
                incomeHeader(currency: currency, codes: codes, activeIndex: activeIndex)
            }
            StatementPlot(points: report.points, cadence: report.chartCadence, balance: balance,
                          currency: currency, selectedIndex: $scrubbedIndex)
            if balance, let comparison = report.comparison {
                comparisonBar(comparison, currency: currency)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .onChange(of: period) { _, _ in scrubbedIndex = nil }
        .onChange(of: currency) { _, _ in scrubbedIndex = nil }
    }

    private func scrubDateLabel(for point: LedgerChartPoint) -> String {
        if balance { return "As of \(point.date.ledgerDayLabel)" }
        if report.chartCadence == .daily { return point.date.ledgerDayLabel }
        return point.date.formatted(.dateTime.month(.wide).year())
    }

    private func incomeHeader(currency: String, codes: [String], activeIndex: Int?) -> some View {
        let activePoint = activeIndex.map { report.points[$0] }
        let incomeVal: Decimal
        let expenseVal: Decimal
        let netVal: Decimal
        if let activePoint {
            incomeVal = -(activePoint.income.values[currency] ?? 0)
            expenseVal = activePoint.expenses.values[currency] ?? 0
            netVal = incomeVal - expenseVal
        } else {
            incomeVal = report.sections[.income]?.totals.values[currency] ?? 0
            expenseVal = report.sections[.expenses]?.totals.values[currency] ?? 0
            netVal = report.netIncome.values[currency] ?? 0
        }
        let showCode = codes.count == 1
        let netTint: Color = netVal > 0 ? LedgerStyle.positive : netVal < 0 ? LedgerStyle.clay : LedgerStyle.ink

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(activePoint.map(scrubDateLabel(for:)) ?? period.activityLabel)
                    .font(.caption.weight(activePoint != nil ? .semibold : .regular))
                    .foregroundStyle(activePoint != nil ? LedgerStyle.accent : LedgerStyle.muted)
                Spacer(minLength: 0)
                if codes.count > 1 {
                    currencyPicker(codes, currency: currency)
                } else {
                    Text(verbatim: currency)
                        .font(.system(.caption2, design: .monospaced).weight(.medium))
                        .foregroundStyle(LedgerStyle.faint)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    metricCell(title: "Income", swatch: LedgerStyle.plotIncome,
                               amount: .init(number: incomeVal, currency: currency), showCode: false)
                    metricCell(title: "Expenses", swatch: LedgerStyle.plotExpenses,
                               amount: .init(number: expenseVal, currency: currency), showCode: false)
                    Spacer(minLength: 4)
                    metricCell(title: "Net", swatch: nil,
                               amount: .init(number: netVal, currency: currency),
                               showCode: false, signed: true, tint: netTint, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 6) {
                    metricRow(title: "Income", swatch: LedgerStyle.plotIncome,
                              amount: .init(number: incomeVal, currency: currency), showCode: showCode)
                    metricRow(title: "Expenses", swatch: LedgerStyle.plotExpenses,
                              amount: .init(number: expenseVal, currency: currency), showCode: showCode)
                    metricRow(title: "Net", swatch: nil,
                              amount: .init(number: netVal, currency: currency), showCode: showCode, signed: true, tint: netTint)
                }
            }
        }
    }

    private func balanceHeader(currency: String, codes: [String], activeIndex: Int?) -> some View {
        let activePoint = activeIndex.map { report.points[$0] }
        let showCode = codes.count == 1

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(activePoint.map(scrubDateLabel(for:)) ?? "As of \(period.end.ledgerDayLabel)")
                    .font(.caption.weight(activePoint != nil ? .semibold : .regular))
                    .foregroundStyle(activePoint != nil ? LedgerStyle.accent : LedgerStyle.muted)
                Spacer(minLength: 0)
                if codes.count > 1 {
                    currencyPicker(codes, currency: currency)
                } else {
                    Text(verbatim: currency)
                        .font(.system(.caption2, design: .monospaced).weight(.medium))
                        .foregroundStyle(LedgerStyle.faint)
                }
            }
            if let activeIndex, let activePoint {
                let current = activePoint.netWorth.values[currency] ?? 0
                let first = report.points.first?.netWorth.values[currency] ?? current
                let periodDelta = current - first
                let priorDelta: Decimal? = activeIndex > 0 ? current - (report.points[activeIndex - 1].netWorth.values[currency] ?? 0) : nil
                let stepTitle = report.chartCadence == .daily ? "Day Δ" : "Month Δ"
                let periodTint: Color = periodDelta > 0 ? LedgerStyle.positive : periodDelta < 0 ? LedgerStyle.clay : LedgerStyle.muted

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        metricCell(title: "Net worth", swatch: LedgerStyle.plotIncome,
                                   amount: .init(number: current, currency: currency),
                                   showCode: false, prominent: true)
                        Spacer(minLength: 4)
                        if let priorDelta {
                            let priorTint: Color = priorDelta > 0 ? LedgerStyle.positive : priorDelta < 0 ? LedgerStyle.clay : LedgerStyle.muted
                            metricCell(title: stepTitle, swatch: nil,
                                       amount: .init(number: priorDelta, currency: currency),
                                       showCode: false, signed: true, tint: priorTint, alignment: .trailing)
                        }
                        metricCell(title: "Period Δ", swatch: nil,
                                   amount: .init(number: periodDelta, currency: currency),
                                   showCode: false, signed: true, tint: periodTint, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        metricRow(title: "Net worth", swatch: LedgerStyle.plotIncome,
                                  amount: .init(number: current, currency: currency), showCode: showCode, prominent: true)
                        if let priorDelta {
                            let priorTint: Color = priorDelta > 0 ? LedgerStyle.positive : priorDelta < 0 ? LedgerStyle.clay : LedgerStyle.muted
                            metricRow(title: stepTitle, swatch: nil,
                                      amount: .init(number: priorDelta, currency: currency), showCode: showCode, signed: true, tint: priorTint)
                        }
                        metricRow(title: "Period Δ", swatch: nil,
                                  amount: .init(number: periodDelta, currency: currency), showCode: showCode, signed: true, tint: periodTint)
                    }
                }
            } else {
                let netWorth = report.netWorth.values[currency] ?? 0
                let assets = report.sections[.assets]?.totals.values[currency] ?? 0
                let liabilities = report.sections[.liabilities]?.totals.values[currency] ?? 0

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        metricCell(title: "Net worth", swatch: LedgerStyle.plotIncome,
                                   amount: .init(number: netWorth, currency: currency),
                                   showCode: false, prominent: true)
                        Spacer(minLength: 4)
                        metricCell(title: "Assets", swatch: nil,
                                   amount: .init(number: assets, currency: currency),
                                   showCode: false, alignment: .trailing)
                        if liabilities != 0 {
                            metricCell(title: "Liabilities", swatch: nil,
                                       amount: .init(number: liabilities, currency: currency),
                                       showCode: false, alignment: .trailing)
                        }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        metricRow(title: "Net worth", swatch: LedgerStyle.plotIncome,
                                  amount: .init(number: netWorth, currency: currency), showCode: showCode, prominent: true)
                        metricRow(title: "Assets", swatch: nil,
                                  amount: .init(number: assets, currency: currency), showCode: showCode)
                        if liabilities != 0 {
                            metricRow(title: "Liabilities", swatch: nil,
                                      amount: .init(number: liabilities, currency: currency), showCode: showCode)
                        }
                    }
                }
            }
        }
    }

    private func metricCell(title: String, swatch: Color?, amount: LedgerAmount, showCode: Bool,
                            signed: Bool = false, prominent: Bool = false, tint: Color = LedgerStyle.ink,
                            alignment: HorizontalAlignment = .leading) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            HStack(spacing: 4) {
                if let swatch {
                    RoundedRectangle(cornerRadius: 1.5).fill(swatch).frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(LedgerStyle.muted)
            }
            LedgerAmountText(amount: amount, showCode: showCode, signed: signed, tint: tint,
                             font: prominent ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }

    private func metricRow(title: String, swatch: Color?, amount: LedgerAmount, showCode: Bool,
                           signed: Bool = false, prominent: Bool = false, tint: Color = LedgerStyle.ink) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(spacing: 5) {
                if let swatch {
                    RoundedRectangle(cornerRadius: 1.5).fill(swatch).frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(title).font(.caption).foregroundStyle(LedgerStyle.muted)
            }
            Spacer(minLength: 0)
            LedgerAmountText(amount: amount, showCode: showCode, signed: signed, tint: tint,
                             font: prominent ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func comparisonBar(_ comparison: LedgerMarketComparison, currency: String) -> some View {
        if let issue = comparison.issue {
            Label(issue, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(LedgerStyle.clay)
        } else {
            let gainCurrency = comparison.basis == .acb ? "CAD" : currency
            HStack(spacing: 16) {
                gain("Unrealized", values: comparison.unrealized, currency: gainCurrency)
                gain("Realized", values: comparison.realized, currency: gainCurrency)
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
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
            HStack(spacing: 3) {
                Text(verbatim: currency).font(.system(.caption2, design: .monospaced).weight(.semibold))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(LedgerStyle.accent)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(LedgerStyle.inset, in: Capsule())
            .contentShape(Rectangle())
        }
        .ledgerInlineMenu()
        .accessibilityLabel("Chart currency: \(currency)")
    }

    private func gain(_ title: String, values: LedgerTotals, currency: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(title).font(.caption2.weight(.medium)).foregroundStyle(LedgerStyle.muted)
            if let number = values.values[currency] {
                LedgerAmountText(amount: .init(number: number, currency: currency), showCode: true, signed: true,
                                 tint: number < 0 ? LedgerStyle.clay : LedgerStyle.positive, quiet: true)
            } else {
                Text("—").font(.caption).foregroundStyle(LedgerStyle.faint)
            }
        }
        .accessibilityElement(children: .combine)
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
    @Binding var selectedIndex: Int?
    @State private var rawSelection: Double?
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
        let scale = StatementChartScale.make(values: ys, balance: balance)
        let bounds = scale.domain
        let ticks = scale.ticks
        let last = max(0, samples.count - 1)
        let xTicks = StatementChartXAxis.make(dates: samples.map(\.date), cadence: cadence, sparse: typeSize.isAccessibilitySize)
        let unit = cadence == .daily ? "Day" : "Month"
        let halfWidth = min(0.40, 0.06 * Double(max(1, samples.count)))
        let xDomain: ClosedRange<Double> = balance
            ? (last == 0 ? -0.5...0.5 : -0.08...(Double(last) + 0.12))
            : -0.45...(Double(last) + 0.45)
        let active = selectedIndex.flatMap { samples.indices.contains($0) ? $0 : nil }

        Chart {
            if let active {
                RuleMark(x: .value(unit, Double(active)))
                    .foregroundStyle(LedgerStyle.faint.opacity(0.65))
                    .lineStyle(StrokeStyle(lineWidth: 0.75))
                    .accessibilityHidden(true)
            }
            ForEach(samples) { point in
                let x = Double(point.id)
                let date = point.date.formatted(cadence == .daily ? .dateTime.month(.wide).day().year() : .dateTime.month(.wide).year())
                if balance {
                    AreaMark(x: .value(unit, x), yStart: .value("Lower bound", bounds.lowerBound), yEnd: .value("Net worth", point.worth))
                        .foregroundStyle(LinearGradient(colors: [LedgerStyle.plotIncome.opacity(0.18), LedgerStyle.plotIncome.opacity(0.01)],
                                                        startPoint: .top, endPoint: .bottom))
                        .accessibilityHidden(true)
                    LineMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                        .foregroundStyle(LedgerStyle.plotIncome)
                        .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                        .accessibilityLabel(date)
                    if let active, point.id == active {
                        PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                            .foregroundStyle(LedgerStyle.plotIncome.opacity(0.26))
                            .symbolSize(110)
                            .accessibilityHidden(true)
                        PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                            .foregroundStyle(LedgerStyle.plotIncome)
                            .symbolSize(34)
                            .accessibilityHidden(true)
                    } else if active == nil && point.id == last {
                        PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                            .foregroundStyle(LedgerStyle.plotIncome)
                            .symbolSize(24)
                            .accessibilityHidden(true)
                    }
                } else {
                    let dimmed = active != nil && active != point.id
                    flowBars(point, x: x, halfWidth: halfWidth, unit: unit, date: date, dimmed: dimmed)
                }
            }
        }
        .accessibilityLabel(balance ? "Net worth over time" : cadence == .daily ? "Income and expenses by day" : "Income and expenses by month")
        .chartXScale(domain: xDomain)
        .chartYScale(domain: bounds)
        .chartXSelection(value: $rawSelection)
        .onChange(of: rawSelection) { _, value in
            guard let value, !samples.isEmpty else {
                selectedIndex = nil
                return
            }
            let clamped = min(max(0, Int(value.rounded())), samples.count - 1)
            if selectedIndex != clamped { selectedIndex = clamped }
        }
        .sensoryFeedback(.selection, trigger: selectedIndex) { _, next in next != nil }
        .chartXAxis {
            // Reserve a consistent X-axis band; render labels via ChartProxy so each label is
            // geometrically centered on its exact bar or data point.
            AxisMarks(values: [0.0]) { _ in
                AxisValueLabel { Color.clear.frame(width: 1, height: 13) }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                if let plotAnchor = proxy.plotFrame {
                    let frame = geo[plotAnchor]
                    ForEach(xTicks, id: \.index) { tick in
                        if let x = proxy.position(forX: Double(tick.index)) {
                            let isSelected = active == tick.index
                            let estHalf = CGFloat(tick.label.count) * 3.1
                            let minX = frame.minX + estHalf
                            let maxX = max(minX, frame.maxX - estHalf)
                            let clampedX = min(max(frame.minX + x, minX), maxX)
                            Text(verbatim: tick.label)
                                .font(.system(size: 9.5, weight: isSelected ? .semibold : .regular).monospacedDigit())
                                .foregroundStyle(isSelected ? LedgerStyle.accent : LedgerStyle.faint)
                                .fixedSize()
                                .position(x: clampedX, y: frame.maxY + 9)
                        }
                    }
                }
            }
            .allowsHitTesting(false)
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks) { value in
                let isZero = value.as(Double.self) == 0
                AxisGridLine(stroke: StrokeStyle(lineWidth: isZero ? 0.75 : 0.5, dash: isZero ? [] : [2, 3]))
                    .foregroundStyle(isZero ? LedgerStyle.faint.opacity(0.75) : LedgerStyle.line)
                AxisValueLabel {
                    if let n = value.as(Double.self) {
                        Text(n.formatted(.number.notation(.compactName).precision(.fractionLength(0...2))))
                            .font(.system(size: 10).monospacedDigit()).foregroundStyle(LedgerStyle.faint)
                            .padding(.trailing, 2)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: height)
    }

    @ChartContentBuilder
    private func flowBars(_ point: Sample, x: Double, halfWidth: Double, unit: String, date: String, dimmed: Bool) -> some ChartContent {
        let sameSide = (point.income > 0 && point.expenses > 0) || (point.income < 0 && point.expenses < 0)
        let innerEdge = sameSide ? halfWidth * 0.1 : -halfWidth
        let opacity = dimmed ? 0.34 : 1.0
        flowBar("Income", amount: point.income, from: x - halfWidth, to: x - innerEdge,
                unit: unit, date: date, color: LedgerStyle.plotIncome.opacity(opacity))
        flowBar("Expenses", amount: point.expenses, from: x + innerEdge, to: x + halfWidth,
                unit: unit, date: date, color: LedgerStyle.plotExpenses.opacity(opacity))
    }

    private func flowBar(_ title: String, amount: Double, from: Double, to: Double,
                         unit: String, date: String, color: Color) -> some ChartContent {
        RectangleMark(xStart: .value(unit, from), xEnd: .value(unit, to),
                      yStart: .value(title, min(0, amount)), yEnd: .value(title, max(0, amount)))
            .foregroundStyle(color)
            .cornerRadius(1.5)
            .accessibilityLabel("\(title), \(date)")
            .accessibilityValue(amount.formatted(.currency(code: currency)))
    }
}

struct AccountTable: View {
    var root: LedgerAccountRow
    var sign: Decimal = 1
    var preferred: String
    var defaults: Set<String>
    @Binding var overrides: [String: Bool]
    var openAccount: (String) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var scale

    private func collapsed(_ path: String) -> Bool { overrides[path] ?? defaults.contains(path) }

    var body: some View {
        let rows = visibleRows
        let multi = root.currencies.count > 1
        let currency = root.currencies.count == 1 ? root.currencies.first : preferred
        let step: CGFloat = typeSize.isAccessibilitySize ? 6 : 14

        ForEach(rows, id: \.node.path) { row in
            let isRoot = row.depth == 0
            let clampedDepth = min(5, row.depth)
            let indent = CGFloat(max(0, clampedDepth - 1)) * step
            VStack(spacing: 0) {
                if isRoot {
                    LedgerRule()
                } else if row.depth == 1 {
                    LedgerRule(opacity: 0.85)
                } else {
                    LedgerRule(opacity: 0.65)
                        .padding(.leading, LedgerStyle.margin + indent + 18)
                }
                HStack(alignment: .top, spacing: 0) {
                    if !isRoot && clampedDepth > 1 {
                        Color.clear.frame(width: indent, height: 1)
                            .accessibilityHidden(true)
                    }
                    disclosure(row.node, isRoot: isRoot)
                    Button { openAccount(row.node.path) } label: {
                        AccountTableLabel(node: row.node, sign: sign, isRoot: isRoot, preferred: currency, showCode: multi || isRoot)
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityAddTraits(isRoot ? .isHeader : [])
                    .accessibilityHint("View account totals and activity")
                }
                .padding(.horizontal, LedgerStyle.margin)
                .background(alignment: .leading) {
                    if !isRoot && clampedDepth > 1 {
                        HStack(spacing: 0) {
                            ForEach(1..<clampedDepth, id: \.self) { _ in
                                ZStack(alignment: .leading) {
                                    Color.clear.frame(width: step)
                                    Rectangle()
                                        .fill(LedgerStyle.line.opacity(0.65))
                                        .frame(width: 1 / max(1, scale))
                                        .padding(.leading, 6)
                                }
                            }
                        }
                        .padding(.leading, LedgerStyle.margin)
                        .accessibilityHidden(true)
                    }
                }
                .background(isRoot ? LedgerStyle.surface : Color.clear)
                if isRoot && (row.node.children.isEmpty || collapsed(row.node.path)) {
                    LedgerRule()
                }
            }
            .padding(.top, isRoot ? 8 : 0)
        }
    }

    @ViewBuilder private func disclosure(_ node: LedgerAccountRow, isRoot: Bool) -> some View {
        let rowHeight: CGFloat = isRoot ? 33 : 30
        if node.children.isEmpty {
            Color.clear.frame(width: isRoot ? 4 : 18, height: 1).accessibilityHidden(true)
        } else {
            let isClosed = collapsed(node.path)
            Button { overrides[node.path] = !isClosed } label: {
                Image(systemName: isClosed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(isRoot ? LedgerStyle.muted : LedgerStyle.faint)
                    .frame(width: 18, height: rowHeight, alignment: .leading)
                    .contentShape(Rectangle().inset(by: -6))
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
    let sign: Decimal
    let isRoot: Bool
    let preferred: String?
    let showCode: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    name.fixedSize()
                    Spacer(minLength: 4)
                    values.fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                name
                values.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.vertical, isRoot ? 7 : 6)
        .frame(minHeight: isRoot ? 33 : 30)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var name: some View {
        Text(verbatim: node.label)
            .font(isRoot ? .subheadline.weight(.semibold) : .footnote.weight(node.children.isEmpty ? .regular : .medium))
            .foregroundStyle(LedgerStyle.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var values: some View {
        VStack(alignment: .trailing, spacing: 2) {
            LedgerAmounts(totals: node.totals.signed(sign), preferred: preferred, showCode: showCode, prominent: isRoot)
            ForEach(node.gains.amounts(preferred: preferred), id: \.currency) { gain in
                LedgerGainText(gain: gain, showCode: showCode || node.gains.values.count > 1)
            }
        }
    }
}

private struct LedgerGainText: View {
    var gain: LedgerAmount
    var showCode = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text("Δ").font(.caption2.weight(.medium)).foregroundStyle(LedgerStyle.faint).accessibilityHidden(true)
            LedgerAmountText(amount: gain, showCode: showCode, signed: true,
                             tint: gain.number < 0 ? LedgerStyle.clay : LedgerStyle.positive, quiet: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Unrealized gain or loss")
    }
}

struct AccountSummary: View {
    var row: LedgerAccountRow?
    var balance: Bool
    var sign: Decimal = 1
    var period: LedgerPeriod
    var preferred: String
    var modeLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    heading.fixedSize()
                    Spacer(minLength: 4)
                    totals.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    heading
                    totals.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            Text("Includes subaccounts · \(modeLabel)")
                .font(.caption2)
                .foregroundStyle(LedgerStyle.faint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.vertical, 10)
        .background(LedgerStyle.surface)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(balance ? "Balance" : "Period total")
                .font(.caption.weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
                .accessibilityAddTraits(.isHeader)
            Text(balance ? "As of \(period.end.ledgerDayLabel)" : period.activityLabel)
                .font(.caption2)
                .foregroundStyle(LedgerStyle.faint)
        }
    }

    @ViewBuilder private var totals: some View {
        if let row {
            VStack(alignment: .trailing, spacing: 2) {
                let values = row.totals.signed(sign).amounts(preferred: preferred)
                let zeroCurrency = row.currencies.count == 1 ? row.currencies.first ?? preferred : preferred
                ForEach(values.isEmpty ? [.init(number: 0, currency: zeroCurrency)] : values, id: \.currency) { value in
                    LedgerAmountText(amount: value, showCode: true, font: .headline.weight(.semibold))
                }
                ForEach(row.gains.amounts(preferred: preferred), id: \.currency) { gain in
                    LedgerGainText(gain: gain)
                }
            }
        } else {
            Text("—").font(.subheadline).foregroundStyle(LedgerStyle.faint)
        }
    }
}
