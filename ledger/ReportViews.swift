import SwiftUI
import Charts

struct ReportCard: View {
    var report: LedgerReport
    var balance: Bool
    var period: LedgerPeriod
    var mode: LedgerValueMode
    @Binding var selectedCurrency: String?

    var body: some View {
        let codes = report.currencies(balance: balance, target: mode.currency)
        let currency = selectedCurrency.flatMap { codes.contains($0) ? $0 : nil } ?? codes.first ?? report.preferredCurrency
        let value = (balance ? report.netWorth : report.netIncome).values[currency, default: 0]
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(balance ? "Net worth" : "Net income")
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    Text(rangeLabel)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(LedgerStyle.chartText)
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text(report.format.number(value, currency: currency))
                        .font(.system(size: 35, weight: .medium, design: .rounded))
                        .monospacedDigit().tracking(-1.15)
                        .foregroundStyle(LedgerStyle.chartInk)
                        .lineLimit(1).minimumScaleFactor(0.5)
                    if codes.count > 1 {
                        Menu {
                            ForEach(codes, id: \.self) { code in
                                Button {
                                    selectedCurrency = code
                                } label: {
                                    if code == currency { Label(code, systemImage: "checkmark") } else { Text(code) }
                                }
                            }
                        } label: {
                            currencyChip(currency, arrow: true)
                        }
                        .accessibilityLabel("Chart currency: \(currency)")
                    } else {
                        currencyChip(currency, arrow: false)
                    }
                    Spacer(minLength: 0)
                }
            }
            StatementPlot(points: report.points, balance: balance, currency: currency)
                .frame(height: 114)
                .accessibilityLabel(balance ? "Net worth over time" : "Income and expenses by period")
            if !balance {
                HStack(spacing: 16) {
                    key("Income", color: LedgerStyle.chartMint)
                    key("Expenses", color: LedgerStyle.chartPeach)
                }
                .padding(.top, 1)
            } else if let comparison = report.comparison {
                Rectangle().fill(.white.opacity(0.17)).frame(height: 1)
                if let issue = comparison.issue {
                    ViewThatFits(in: .horizontal) {
                        Label(issue, systemImage: "info.circle").lineLimit(1)
                        Label(issue, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption).foregroundStyle(LedgerStyle.chartPeach)
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        gain("Unrealized", values: comparison.unrealized, currency: comparison.basis == .acb ? "CAD" : currency)
                        gain("Realized", values: comparison.realized, currency: comparison.basis == .acb ? "CAD" : currency)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .background {
            RoundedRectangle(cornerRadius: 21)
                .fill(LinearGradient(colors: [LedgerStyle.pine, LedgerStyle.pineLight], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    private var rangeLabel: String {
        guard let start = period.start else { return "All time" }
        if start == period.end { return start.formatted(.dateTime.month(.abbreviated).day()) }
        let formatter = DateIntervalFormatter()
        formatter.calendar = LedgerDates.calendar
        formatter.dateTemplate = LedgerDates.calendar.isDate(start, equalTo: period.end, toGranularity: .year) ? "MMMd" : "yMMMd"
        return formatter.string(from: start, to: period.end)
    }

    private func currencyChip(_ currency: String, arrow: Bool) -> some View {
        HStack(spacing: 3) {
            Text(currency).font(.system(size: 10, weight: .semibold, design: .monospaced)).tracking(0.6)
            if arrow { Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)) }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .foregroundStyle(LedgerStyle.chartText)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
    }

    private func gain(_ title: String, values: LedgerTotals, currency: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2.weight(.medium)).foregroundStyle(LedgerStyle.chartText)
            if let amount = values.values[currency] {
                Text(report.format.amount(.init(number: amount, currency: currency), signed: true))
                    .font(.footnote.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(amount < 0 ? LedgerStyle.chartPeach : LedgerStyle.chartMint)
                    .lineLimit(1).minimumScaleFactor(0.72)
            } else {
                Text("—").font(.footnote).foregroundStyle(LedgerStyle.chartText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func key(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(title).font(.caption2.weight(.medium)).foregroundStyle(LedgerStyle.chartText)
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
    var balance: Bool
    var currency: String

    private var samples: [Sample] {
        points.enumerated().map { i, point in
            Sample(id: i, date: point.date,
                   income: NSDecimalNumber(decimal: point.income.values[currency] ?? 0).doubleValue,
                   expenses: NSDecimalNumber(decimal: point.expenses.values[currency] ?? 0).doubleValue,
                   worth: NSDecimalNumber(decimal: point.netWorth.values[currency] ?? 0).doubleValue)
        }
    }

    var body: some View {
        let samples = samples
        let ys = balance ? samples.map(\.worth) : samples.flatMap { [$0.income, $0.expenses, 0] }
        let ticks = Self.grid(for: ys, balance: balance)
        let bounds = (ticks.first ?? 0)...(ticks.last ?? 1)
        let last = max(0, samples.count - 1)
        let xLabels = Array(Set([0, last / 3, 2 * last / 3, last])).sorted().map(Double.init)
        Chart(samples) { point in
            if balance {
                AreaMark(x: .value("Period", Double(point.id)), yStart: .value("Lower bound", bounds.lowerBound), yEnd: .value("Net worth", point.worth))
                    .foregroundStyle(LinearGradient(colors: [LedgerStyle.chartMint.opacity(0.30), LedgerStyle.chartMint.opacity(0.01)], startPoint: .top, endPoint: .bottom))
                    .accessibilityHidden(true)
                LineMark(x: .value("Period", Double(point.id)), y: .value("Net worth", point.worth))
                    .foregroundStyle(LedgerStyle.chartMint).lineStyle(StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                if point.id == last {
                    PointMark(x: .value("Period", Double(point.id)), y: .value("Net worth", point.worth))
                        .foregroundStyle(LedgerStyle.chartMint).symbolSize(39)
                }
            } else {
                BarMark(x: .value("Period", Double(point.id)), y: .value("Income", point.income), width: .fixed(9))
                    .position(by: .value("Type", "Income"), axis: .horizontal, span: .fixed(23))
                    .cornerRadius(2).foregroundStyle(LedgerStyle.chartMint)
                BarMark(x: .value("Period", Double(point.id)), y: .value("Expenses", point.expenses), width: .fixed(9))
                    .position(by: .value("Type", "Expenses"), axis: .horizontal, span: .fixed(23))
                    .cornerRadius(2).foregroundStyle(LedgerStyle.chartPeach)
            }
        }
        .chartXScale(domain: -0.67...(Double(last) + 0.82))
        .chartYScale(domain: bounds)
        .chartXAxis {
            AxisMarks(values: xLabels) { value in
                AxisValueLabel(centered: false) {
                    if let i = value.as(Double.self).map(Int.init), samples.indices.contains(i) {
                        Text(dateLabel(samples[i].date))
                            .font(.system(size: 9, weight: .medium)).foregroundStyle(LedgerStyle.chartText)
                            .padding(.top, 3)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks) { value in
                let isZero = value.as(Double.self) == 0
                AxisGridLine(stroke: StrokeStyle(lineWidth: isZero ? 1 : 0.7, dash: isZero ? [] : [3, 4]))
                    .foregroundStyle(.white.opacity(isZero ? 0.45 : 0.22))
                AxisValueLabel {
                    if let n = value.as(Double.self) {
                        Text(n.formatted(.number.notation(.compactName).precision(.fractionLength(0...2))))
                            .font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(LedgerStyle.chartText)
                            .padding(.trailing, 6)
                    }
                }
            }
        }
        .chartLegend(.hidden)
    }

    private func dateLabel(_ date: Date) -> String {
        guard let first = points.first?.date, let last = points.last?.date else { return "" }
        return date.formatted(last.timeIntervalSince(first) > 365 * 86_400 ? .dateTime.month(.abbreviated).year(.twoDigits) : .dateTime.month(.abbreviated).day())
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
    var category: LedgerCategory
    var root: LedgerAccountRow
    var preferred: String
    var defaults: Set<String>
    @Binding var overrides: [String: Bool]
    var openAccount: (String) -> Void

    private func collapsed(_ path: String) -> Bool { overrides[path] ?? defaults.contains(path) }

    var body: some View {
        let rows = visibleRows
        let multi = root.currencies.count > 1
        let currency = root.currencies.count == 1 ? root.currencies.first : preferred
        ForEach(rows, id: \.node.path) { row in
            let first = row.depth == 0
            let last = row.node.path == rows.last?.node.path
            let shape = UnevenRoundedRectangle(topLeadingRadius: first ? 15 : 0, bottomLeadingRadius: last ? 15 : 0,
                                               bottomTrailingRadius: last ? 15 : 0, topTrailingRadius: first ? 15 : 0)
            HStack(alignment: .top, spacing: 0) {
                disclosure(row.node, root: first)
                Button { openAccount(row.node.path) } label: {
                    AccountTableLabel(node: row.node, category: first ? category : nil, preferred: currency, showCode: multi || first)
                }
                .buttonStyle(LedgerPress())
                .accessibilityAddTraits(first ? .isHeader : [])
                .accessibilityHint("View transactions")
            }
            .padding(.leading, 6 + CGFloat(min(7, max(0, row.depth - 1))) * 12)
            .padding(.trailing, 11)
            .background(first ? LedgerStyle.inset : LedgerStyle.surface, in: shape)
            .overlay(alignment: .bottom) {
                LedgerRule().padding(.horizontal, last ? 9 : 11).allowsHitTesting(false)
            }
            .padding(.bottom, last ? 10 : 0)
        }
    }

    private func disclosure(_ node: LedgerAccountRow, root: Bool) -> some View {
        let isClosed = collapsed(node.path)
        return Group {
            if node.children.isEmpty {
                Color.clear.frame(width: 29, height: 1)
            } else {
                Button { overrides[node.path] = !isClosed } label: {
                    Image(systemName: isClosed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(LedgerStyle.accent)
                        .frame(width: 29, height: root ? 40 : 33)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
                .accessibilityLabel("\(isClosed ? "Expand" : "Collapse") \(node.label)")
            }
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
    let category: LedgerCategory?
    let preferred: String?
    let showCode: Bool

    var body: some View {
        let values = node.totals.amounts(preferred: preferred)
        let gains = node.gains.amounts(preferred: preferred)
        let grid = values.count > 3
        VStack(alignment: .trailing, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let category {
                    Image(systemName: category.symbol).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(category == .expenses || category == .liabilities ? LedgerStyle.clay : LedgerStyle.accent)
                        .accessibilityHidden(true)
                }
                Text(node.label)
                    .font(category == nil ? .footnote.weight(node.children.isEmpty ? .regular : .semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(LedgerStyle.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !grid {
                    LedgerAmounts(totals: node.totals, preferred: preferred, showCode: showCode, prominent: category != nil, dividers: values.count > 1)
                        .frame(maxWidth: values.count > 1 ? 134 : nil, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(LedgerStyle.faint).frame(width: 9).accessibilityHidden(true)
            }
            if grid {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .trailing), count: 2), spacing: 3) {
                    ForEach(values, id: \.currency) { value in
                        VStack(alignment: .trailing, spacing: 3) {
                            LedgerRule()
                            LedgerAmountText(amount: value, column: true)
                        }
                    }
                }
                .padding(.trailing, 15)
            }
            ForEach(gains, id: \.currency) { gain in
                HStack(spacing: 4) {
                    Text("Δ").font(.caption2.weight(.semibold)).foregroundStyle(LedgerStyle.faint).accessibilityHidden(true)
                    LedgerAmountText(amount: gain, signed: true, tint: gain.number < 0 ? LedgerStyle.clay : LedgerStyle.accent, quiet: true, column: showCode)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Unrealized gain or loss")
                .padding(.trailing, 15)
            }
        }
        .frame(minHeight: category == nil ? 33 : 40)
        .padding(.vertical, values.count > 1 || !gains.isEmpty ? 5 : 0)
        .contentShape(Rectangle())
    }
}
