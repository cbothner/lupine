import SwiftUI
import Charts
#if os(iOS)
import UIKit
#endif

struct StatementSummary: View {
    var report: LedgerReport
    var balance: Bool
    var period: LedgerPeriod
    var mode: LedgerValueMode
    var today: Date
    @Binding var selectedCurrency: String?
    @Binding var selectedBalanceCurrencies: Set<String>?
    var onSelectMonth: ((Date) -> Void)? = nil
    var onJumpToDate: ((Date) -> Void)? = nil
    @State private var scrubbedIndex: Int?
    @State private var scrubbedRange: ClosedRange<Int>?
    @State private var showingBalancePicker = false
    @Environment(\.ledgerFormat) private var format

    var body: some View {
        let codes = report.currencies(balance: balance, target: mode.currency)
        let incomeCurrency = selectedCurrency.flatMap { codes.contains($0) ? $0 : nil } ?? codes.first ?? report.preferredCurrency
        let defaultBalanceCodes = StatementCurrencySelection.defaultSelection(codes: codes, mode: mode, points: report.points)
        let resolvedBalanceCodes = StatementCurrencySelection.resolved(
            codes: codes,
            selected: selectedBalanceCurrencies,
            mode: mode,
            points: report.points
        )
        let balanceCodes = resolvedBalanceCodes.isEmpty ? [report.preferredCurrency] : resolvedBalanceCodes
        let plottedCurrencies = balance ? balanceCodes : [incomeCurrency]
        let plottedCount = balance
            ? StatementChartCutoff.plottedCount(
                dates: report.points.map(\.date),
                cadence: report.chartCadence,
                periodStart: period.start,
                today: today
            )
            : report.points.count
        let activeRange = scrubbedRange.flatMap { range -> ClosedRange<Int>? in
            guard plottedCount >= 2 else { return nil }
            let lower = min(max(0, range.lowerBound), plottedCount - 1)
            let upper = min(max(0, range.upperBound), plottedCount - 1)
            return min(lower, upper)...max(lower, upper)
        }
        let activeIndex = activeRange == nil ? scrubbedIndex.flatMap { (0..<plottedCount).contains($0) ? $0 : nil } : nil

        VStack(alignment: .leading, spacing: 7) {
            if balance {
                balanceHeader(currencies: balanceCodes, codes: codes, defaultCodes: defaultBalanceCodes,
                              activeIndex: activeIndex, activeRange: activeRange)
            } else {
                incomeHeader(currency: incomeCurrency, codes: codes, activeIndex: activeIndex, activeRange: activeRange)
            }
            let doubleTapAction: ((Int) -> Void)? = if report.chartCadence == .monthly, let onSelectMonth {
                { index in
                    guard report.points.indices.contains(index) else { return }
                    onSelectMonth(report.points[index].date)
                }
            } else if report.chartCadence == .daily, let onJumpToDate {
                { index in
                    guard report.points.indices.contains(index) else { return }
                    let point = report.points[index]
                    onJumpToDate(balance ? min(point.date, today) : point.date)
                }
            } else {
                nil
            }
            StatementPlot(
                points: report.points,
                plottedCount: plottedCount,
                cadence: report.chartCadence,
                balance: balance,
                currencies: plottedCurrencies,
                selectedIndex: $scrubbedIndex,
                selectedRange: $scrubbedRange,
                onDoubleTap: doubleTapAction
            )
            if balance, let comparison = report.comparison {
                comparisonBar(comparison, currencies: balanceCodes)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .onChange(of: period) { _, _ in
            scrubbedIndex = nil
            scrubbedRange = nil
        }
        .onChange(of: plottedCurrencies) { _, _ in
            scrubbedIndex = nil
            scrubbedRange = nil
        }
    }

    private func scrubDateLabel(for point: LedgerChartPoint) -> String {
        if balance { return "As of \(min(point.date, today).ledgerDayLabel)" }
        if report.chartCadence == .daily { return point.date.ledgerDayLabel }
        return point.date.formatted(.dateTime.month(.wide).year())
    }

    private func scrubRangeLabel(for range: ClosedRange<Int>) -> String {
        let startPoint = report.points[range.lowerBound]
        let endPoint = report.points[range.upperBound]
        if range.lowerBound == range.upperBound {
            return scrubDateLabel(for: startPoint)
        }
        let startDate = balance ? min(startPoint.date, today) : startPoint.date
        let endDate = balance ? min(endPoint.date, today) : endPoint.date
        let formatter = DateIntervalFormatter()
        formatter.calendar = LedgerDates.calendar
        formatter.dateTemplate = (balance || report.chartCadence == .daily) ? "yMMMd" : "yMMM"
        return formatter.string(from: startDate, to: endDate)
    }

    private func percentLabel(_ ratio: Double) -> String {
        let rounded = (ratio * 1000).rounded() / 1000
        let normalized = rounded == 0 ? 0 : rounded
        let style = FloatingPointFormatStyle<Double>.Percent.percent
            .precision(.fractionLength(1))
            .sign(strategy: .always(includingZero: false))
            .locale(format.localeIdentifier.map(Locale.init(identifier:)) ?? .current)
        return normalized.formatted(style).replacingOccurrences(of: "-", with: "−")
    }

    private func incomeHeader(currency: String, codes: [String], activeIndex: Int?, activeRange: ClosedRange<Int>?) -> some View {
        let activePoint = activeIndex.map { report.points[$0] }
        let headerLabel = activeRange.map(scrubRangeLabel(for:)) ?? activePoint.map(scrubDateLabel(for:))
        let incomeVal: Decimal
        let expenseVal: Decimal
        let netVal: Decimal
        if let activeRange, let summary = StatementChartRange.flowSummary(points: report.points, range: activeRange, currency: currency) {
            incomeVal = summary.income
            expenseVal = summary.expenses
            netVal = summary.net
        } else if let activePoint {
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
                Text(headerLabel ?? period.activityLabel)
                    .font(.caption.weight(headerLabel != nil ? .semibold : .regular))
                    .foregroundStyle(headerLabel != nil ? LedgerStyle.accent : LedgerStyle.muted)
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

    private func balanceHeader(currencies: [String], codes: [String], defaultCodes: [String],
                               activeIndex: Int?, activeRange: ClosedRange<Int>?) -> some View {
        let activePoint = activeIndex.map { report.points[$0] }
        let headerLabel = activeRange.map(scrubRangeLabel(for:)) ?? activePoint.map(scrubDateLabel(for:))
        let singleCurrency = currencies.first ?? report.preferredCurrency
        let showCode = codes.count == 1

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(headerLabel ?? "As of \(period.end.ledgerDayLabel)")
                    .font(.caption.weight(headerLabel != nil ? .semibold : .regular))
                    .foregroundStyle(headerLabel != nil ? LedgerStyle.accent : LedgerStyle.muted)
                Spacer(minLength: 0)
                if codes.count > 1 {
                    balanceCurrencyPicker(codes: codes, defaultCodes: defaultCodes, active: currencies)
                } else {
                    Text(verbatim: singleCurrency)
                        .font(.system(.caption2, design: .monospaced).weight(.medium))
                        .foregroundStyle(LedgerStyle.faint)
                }
            }
            if currencies.count > 1 {
                multiSeriesLegend(currencies: currencies, activePoint: activePoint, activeRange: activeRange)
            } else if let activeRange,
                      let info = StatementChartRange.balanceDelta(points: report.points, range: activeRange, currency: singleCurrency) {
                let currency = singleCurrency
                let deltaTint: Color = info.delta > 0 ? LedgerStyle.positive : info.delta < 0 ? LedgerStyle.clay : LedgerStyle.muted
                let pct = info.percent.map(percentLabel)

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        metricCell(title: "Change", swatch: deltaTint,
                                   amount: .init(number: info.delta, currency: currency),
                                   showCode: false, signed: true, prominent: true, tint: deltaTint, detail: pct)
                        Spacer(minLength: 4)
                        metricCell(title: "Start", swatch: nil,
                                   amount: .init(number: info.start, currency: currency),
                                   showCode: false, alignment: .trailing)
                        metricCell(title: "End", swatch: nil,
                                   amount: .init(number: info.end, currency: currency),
                                   showCode: false, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        metricRow(title: "Change", swatch: deltaTint,
                                  amount: .init(number: info.delta, currency: currency),
                                  showCode: showCode, signed: true, prominent: true, tint: deltaTint, detail: pct)
                        metricRow(title: "Start", swatch: nil,
                                  amount: .init(number: info.start, currency: currency), showCode: showCode)
                        metricRow(title: "End", swatch: nil,
                                  amount: .init(number: info.end, currency: currency), showCode: showCode)
                    }
                }
            } else if let activeIndex, let activePoint {
                let currency = singleCurrency
                let current = activePoint.netWorth.values[currency] ?? 0
                let first = report.points.first?.netWorth.values[currency] ?? current
                let periodDelta = current - first
                let priorDelta: Decimal? = activeIndex > 0 ? current - (report.points[activeIndex - 1].netWorth.values[currency] ?? 0) : nil
                let stepTitle = report.chartCadence == .daily ? "Day Δ" : "Month Δ"
                let periodTint: Color = periodDelta > 0 ? LedgerStyle.positive : periodDelta < 0 ? LedgerStyle.clay : LedgerStyle.muted

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        metricCell(title: "Net worth", swatch: LedgerStyle.accent,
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
                        metricRow(title: "Net worth", swatch: LedgerStyle.accent,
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
                let currency = singleCurrency
                let netWorth = report.netWorth.values[currency] ?? 0
                let assets = report.sections[.assets]?.totals.values[currency] ?? 0
                let liabilities = report.sections[.liabilities]?.totals.values[currency] ?? 0

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        metricCell(title: "Net worth", swatch: LedgerStyle.accent,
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
                        metricRow(title: "Net worth", swatch: LedgerStyle.accent,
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

    private func multiSeriesLegend(currencies: [String], activePoint: LedgerChartPoint?, activeRange: ClosedRange<Int>?) -> some View {
        let maxVisible = 6
        let visibleCount = currencies.count > maxVisible ? maxVisible - 1 : currencies.count
        let hiddenCount = currencies.count - visibleCount
        let values = activePoint?.netWorth.values ?? report.netWorth.values

        return LedgerFlowLayout(spacing: 6, lineSpacing: 5) {
            ForEach(0..<visibleCount, id: \.self) { index in
                let code = currencies[index]
                let rangeDelta = activeRange.flatMap { StatementChartRange.balanceDelta(points: report.points, range: $0, currency: code) }
                let number = rangeDelta?.delta ?? (values[code] ?? 0)
                let signed = rangeDelta != nil
                let textTint: Color = if let rangeDelta {
                    rangeDelta.delta > 0 ? LedgerStyle.positive : rangeDelta.delta < 0 ? LedgerStyle.clay : LedgerStyle.muted
                } else {
                    LedgerStyle.ink
                }
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(LedgerStyle.chartColor(at: index))
                        .frame(width: 7, height: 3)
                        .accessibilityHidden(true)
                    Text(verbatim: code)
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(LedgerStyle.muted)
                    Text(format.number(number, currency: code, signed: signed))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(textTint)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(LedgerStyle.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(LedgerStyle.line.opacity(0.85), lineWidth: 0.5).allowsHitTesting(false))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(format.amount(.init(number: number, currency: code), signed: signed))
            }
            if hiddenCount > 0 {
                Button { showingBalancePicker = true } label: {
                    LedgerOverflowBadge(count: hiddenCount)
                }
                .buttonStyle(LedgerPress())
                .accessibilityHint("Choose currencies to plot")
            }
        }
    }

    private func balanceCurrencyPicker(codes: [String], defaultCodes: [String], active: [String]) -> some View {
        let title = StatementCurrencySelection.pickerLabel(active: active, total: codes.count)
        return Button { showingBalancePicker = true } label: {
            HStack(spacing: 4) {
                if active.count > 1 {
                    HStack(spacing: 2) {
                        ForEach(0..<min(3, active.count), id: \.self) { idx in
                            Circle()
                                .fill(LedgerStyle.chartColor(at: idx))
                                .frame(width: 5, height: 5)
                        }
                    }
                    .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(LedgerStyle.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(LedgerStyle.inset, in: Capsule())
            .contentShape(Rectangle().inset(by: -4))
        }
        .buttonStyle(LedgerPress())
        .accessibilityLabel("Chart currencies: \(active.joined(separator: ", "))")
        .accessibilityHint("Select one or more currencies to plot")
        .popover(isPresented: $showingBalancePicker, attachmentAnchor: .rect(.bounds)) {
            ChartCurrencyPopover(
                codes: codes,
                defaultCodes: defaultCodes,
                latestValues: report.netWorth.values,
                selected: $selectedBalanceCurrencies,
                active: active
            )
            .presentationCompactAdaptation(.popover)
        }
    }

    private func metricCell(title: String, swatch: Color?, amount: LedgerAmount, showCode: Bool,
                            signed: Bool = false, prominent: Bool = false, tint: Color = LedgerStyle.ink,
                            alignment: HorizontalAlignment = .leading, detail: String? = nil) -> some View {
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
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                LedgerAmountText(amount: amount, showCode: showCode, signed: signed, tint: tint,
                                 font: prominent ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
                if let detail {
                    Text(verbatim: detail)
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(tint.opacity(0.88))
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }

    private func metricRow(title: String, swatch: Color?, amount: LedgerAmount, showCode: Bool,
                           signed: Bool = false, prominent: Bool = false, tint: Color = LedgerStyle.ink,
                           detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(spacing: 5) {
                if let swatch {
                    RoundedRectangle(cornerRadius: 1.5).fill(swatch).frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(title).font(.caption).foregroundStyle(LedgerStyle.muted)
            }
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                LedgerAmountText(amount: amount, showCode: showCode, signed: signed, tint: tint,
                                 font: prominent ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
                if let detail {
                    Text(verbatim: detail)
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(tint.opacity(0.88))
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func comparisonBar(_ comparison: LedgerMarketComparison, currencies: [String]) -> some View {
        if let issue = comparison.issue {
            Label(issue, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(LedgerStyle.clay)
        } else {
            let fallback = currencies.first ?? report.preferredCurrency
            let matching = currencies.filter {
                comparison.unrealized.values[$0] != nil || comparison.realized.values[$0] != nil
            }
            let gainCurrencies = comparison.basis == .acb ? ["CAD"] : (matching.isEmpty ? [fallback] : matching)

            if gainCurrencies.count == 1, let currency = gainCurrencies.first {
                HStack(spacing: 16) {
                    gain("Unrealized", values: comparison.unrealized, currency: currency)
                    gain("Realized", values: comparison.realized, currency: currency)
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    multiGain("Unrealized", values: comparison.unrealized, currencies: gainCurrencies)
                    multiGain("Realized", values: comparison.realized, currencies: gainCurrencies)
                }
                .padding(.top, 2)
            }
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

    private func multiGain(_ title: String, values: LedgerTotals, currencies: [String]) -> some View {
        let items = currencies.compactMap { code in
            values.values[code].map { LedgerAmount(number: $0, currency: code) }
        }
        let preview = LedgerAmountPreview.make(from: items, maxLines: 4)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
            if items.isEmpty {
                Text("—").font(.caption).foregroundStyle(LedgerStyle.faint)
            } else {
                LedgerFlowLayout(spacing: 8, lineSpacing: 3) {
                    ForEach(preview.visible, id: \.currency) { amount in
                        LedgerAmountText(amount: amount, showCode: true, signed: true,
                                         tint: amount.number < 0 ? LedgerStyle.clay : LedgerStyle.positive, quiet: true)
                    }
                    if preview.isTruncated {
                        LedgerOverflowBadge(count: preview.hiddenCount)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ChartCurrencyPopover: View {
    let codes: [String]
    let defaultCodes: [String]
    let latestValues: [String: Decimal]
    @Binding var selected: Set<String>?
    @Environment(\.ledgerFormat) private var format
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Set<String>
    @State private var query = ""

    init(codes: [String], defaultCodes: [String], latestValues: [String: Decimal],
         selected: Binding<Set<String>?>, active: [String]) {
        self.codes = codes
        self.defaultCodes = defaultCodes
        self.latestValues = latestValues
        self._selected = selected
        _draft = State(initialValue: Set(active))
    }

    private var fiatCodes: [String] { codes.filter { LedgerFormat.isMoney($0) } }
    private var hasMixedKinds: Bool { !fiatCodes.isEmpty && fiatCodes.count < codes.count }

    private var filteredCodes: [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return codes }
        return codes.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    private var colorMap: [String: Color] {
        let ordered = codes.filter { draft.contains($0) }
        var map: [String: Color] = [:]
        for (index, code) in ordered.enumerated() {
            map[code] = LedgerStyle.chartColor(at: index)
        }
        return map
    }

    var body: some View {
        let colors = colorMap
        let visible = filteredCodes
        let rowHeight: CGFloat = 36
        let listHeight = min(CGFloat(max(1, visible.count)) * rowHeight, 260)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(draft.isEmpty ? "Select currencies" : "\(draft.count) of \(codes.count) selected")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LedgerStyle.ink)
                    .monospacedDigit()
                Spacer(minLength: 4)
                Button("Done") { dismiss() }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LedgerStyle.accent)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 7)
            .fixedSize(horizontal: false, vertical: true)

            presetActions
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .fixedSize(horizontal: false, vertical: true)

            if codes.count > 8 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                        .accessibilityHidden(true)
                    TextField("Filter currencies", text: $query)
                        .font(.caption)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.characters)
                        #endif
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(LedgerStyle.faint)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear filter")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 7))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .fixedSize(horizontal: false, vertical: true)
            }

            LedgerRule()

            ScrollView {
                if visible.isEmpty {
                    Text("No matching currencies")
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.muted)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(visible, id: \.self) { code in
                            let isSelected = draft.contains(code)
                            let tint = colors[code] ?? LedgerStyle.accent
                            let value = latestValues[code] ?? 0
                            Button { toggle(code) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(isSelected ? tint : LedgerStyle.line)
                                        .accessibilityHidden(true)
                                    Text(verbatim: code)
                                        .font(.system(.caption, design: .monospaced).weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? LedgerStyle.ink : LedgerStyle.muted)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    Text(format.number(value, currency: code))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(LedgerStyle.muted)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: rowHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(LedgerPress())
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityLabel("\(code), \(format.number(value, currency: code))")
                            if code != visible.last {
                                LedgerRule(opacity: 0.55).padding(.leading, 34)
                            }
                        }
                    }
                }
            }
            .frame(minHeight: 44, idealHeight: listHeight, maxHeight: listHeight)
        }
        .frame(width: 260)
        .background(LedgerStyle.background)
    }

    @ViewBuilder private var presetActions: some View {
        let defaultSet = Set(defaultCodes)
        let fiatSet = Set(fiatCodes)
        LedgerFlowLayout(spacing: 5, lineSpacing: 5) {
            if codes.count > defaultCodes.count, draft != defaultSet, !(hasMixedKinds && defaultSet == fiatSet) {
                presetButton(defaultCodes.count > 1 ? "Top \(defaultCodes.count)" : defaultCodes.first ?? "Reset") {
                    draft = defaultSet
                    selected = nil
                }
            }
            if hasMixedKinds, draft != fiatSet {
                presetButton("Cash") {
                    draft = fiatSet
                    selected = defaultSet == fiatSet ? nil : fiatSet
                }
            }
            if draft.count < codes.count {
                presetButton("All") {
                    let all = Set(codes)
                    draft = all
                    selected = all
                }
            }
            if !draft.isEmpty {
                presetButton("Clear") {
                    draft = []
                }
            }
        }
    }

    private func presetButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(LedgerStyle.inset, in: Capsule())
        }
        .buttonStyle(LedgerPress())
    }

    private func toggle(_ code: String) {
        if draft.contains(code) {
            draft.remove(code)
        } else {
            draft.insert(code)
        }
        if !draft.isEmpty {
            selected = draft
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

    struct SeriesPoint: Identifiable {
        let id: Int
        var date: Date
        var value: Double
    }

    struct BalanceSeries: Identifiable {
        let currency: String
        let color: Color
        let points: [SeriesPoint]
        var id: String { currency }
    }

    var points: [LedgerChartPoint]
    var plottedCount: Int
    var cadence: LedgerChartCadence
    var balance: Bool
    var currencies: [String]
    @Binding var selectedIndex: Int?
    @Binding var selectedRange: ClosedRange<Int>?
    var onDoubleTap: ((Int) -> Void)? = nil
    @State private var rawSelection: Double?
    @ScaledMetric(relativeTo: .caption2) private var singleHeight = 96.0
    @ScaledMetric(relativeTo: .caption2) private var multiHeight = 116.0
    @Environment(\.dynamicTypeSize) private var typeSize

    private var primaryCurrency: String { currencies.first ?? "CAD" }
    private var isMultiLine: Bool { balance && currencies.count > 1 }
    private var visibleCount: Int { min(max(0, plottedCount), points.count) }

    private var samples: [Sample] {
        let code = primaryCurrency
        return points.prefix(visibleCount).enumerated().map { i, point in
            // Plot the contribution to net income: income increases it, expenses decrease it.
            Sample(id: i, date: point.date,
                   income: NSDecimalNumber(decimal: -(point.income.values[code] ?? 0)).doubleValue,
                   expenses: NSDecimalNumber(decimal: -(point.expenses.values[code] ?? 0)).doubleValue,
                   worth: NSDecimalNumber(decimal: point.netWorth.values[code] ?? 0).doubleValue)
        }
    }

    private var balanceSeries: [BalanceSeries] {
        let plotted = points.prefix(visibleCount)
        return currencies.enumerated().map { index, code in
            let pts = plotted.enumerated().map { i, point in
                SeriesPoint(
                    id: i,
                    date: point.date,
                    value: NSDecimalNumber(decimal: point.netWorth.values[code] ?? 0).doubleValue
                )
            }
            return BalanceSeries(currency: code, color: LedgerStyle.chartColor(at: index), points: pts)
        }
    }

    var body: some View {
        let multi = isMultiLine
        let samples = multi ? [] : self.samples
        let seriesList = multi ? self.balanceSeries : []
        let pointCount = points.count
        let ys: [Double] = if multi {
            seriesList.flatMap { $0.points.map(\.value) }
        } else if balance {
            samples.map(\.worth)
        } else {
            samples.flatMap { [$0.income, $0.expenses, 0] }
        }
        let scale = StatementChartScale.make(values: ys, balance: balance)
        let bounds = scale.domain
        let ticks = scale.ticks
        let last = max(0, pointCount - 1)
        let visibleCount = self.visibleCount
        let lastPlotted = visibleCount - 1
        let xTicks = StatementChartXAxis.make(dates: points.map(\.date), cadence: cadence, sparse: typeSize.isAccessibilitySize)
        let unit = cadence == .daily ? "Day" : "Month"
        let halfWidth = min(0.40, 0.06 * Double(max(1, pointCount)))
        let xDomain: ClosedRange<Double> = balance
            ? (last == 0 ? -0.5...0.5 : -0.08...(Double(last) + 0.12))
            : -0.45...(Double(last) + 0.45)
        let activeRange = selectedRange.flatMap { range -> ClosedRange<Int>? in
            guard visibleCount >= 2 else { return nil }
            let lower = min(max(0, range.lowerBound), visibleCount - 1)
            let upper = min(max(0, range.upperBound), visibleCount - 1)
            return min(lower, upper)...max(lower, upper)
        }
        let active = activeRange == nil ? selectedIndex.flatMap { (0..<visibleCount).contains($0) ? $0 : nil } : nil
        let rangeTint: Color = {
            guard let activeRange, balance, !multi,
                  activeRange.lowerBound < samples.count, activeRange.upperBound < samples.count else {
                return LedgerStyle.accent
            }
            let diff = samples[activeRange.upperBound].worth - samples[activeRange.lowerBound].worth
            return diff > 0 ? LedgerStyle.positive : diff < 0 ? LedgerStyle.clay : LedgerStyle.accent
        }()
        let multiStrokeWidth: CGFloat = seriesList.count <= 4 ? 1.75 : 1.4

        Chart {
            if let activeRange {
                let xStart = balance ? Double(activeRange.lowerBound) : Double(activeRange.lowerBound) - halfWidth
                let xEnd = balance ? Double(activeRange.upperBound) : Double(activeRange.upperBound) + halfWidth
                if !balance || activeRange.lowerBound < activeRange.upperBound {
                    RectangleMark(
                        xStart: .value(unit, xStart),
                        xEnd: .value(unit, xEnd),
                        yStart: .value("Lower bound", bounds.lowerBound),
                        yEnd: .value("Upper bound", bounds.upperBound)
                    )
                    .foregroundStyle(rangeTint.opacity(balance && !multi ? 0.11 : 0.08))
                    .accessibilityHidden(true)
                }
            }
            if let active {
                RuleMark(x: .value(unit, Double(active)))
                    .foregroundStyle(LedgerStyle.faint.opacity(0.65))
                    .lineStyle(StrokeStyle(lineWidth: 0.75))
                    .accessibilityHidden(true)
            }
            if multi {
                ForEach(seriesList) { series in
                    ForEach(series.points) { point in
                        let x = Double(point.id)
                        let date = point.date.formatted(cadence == .daily ? .dateTime.month(.wide).day().year() : .dateTime.month(.wide).year())
                        LineMark(
                            x: .value(unit, x),
                            y: .value("Balance", point.value),
                            series: .value("Currency", series.currency)
                        )
                        .foregroundStyle(series.color)
                        .lineStyle(StrokeStyle(lineWidth: multiStrokeWidth, lineCap: .round, lineJoin: .round))
                        .accessibilityLabel("\(series.currency), \(date)")
                    }
                    if let activeRange {
                        let endpoints = activeRange.lowerBound == activeRange.upperBound
                            ? [activeRange.lowerBound]
                            : [activeRange.lowerBound, activeRange.upperBound]
                        ForEach(endpoints, id: \.self) { endpoint in
                            if endpoint < series.points.count {
                                let point = series.points[endpoint]
                                let x = Double(point.id)
                                if seriesList.count <= 5 {
                                    PointMark(x: .value(unit, x), y: .value("Balance", point.value))
                                        .foregroundStyle(series.color.opacity(0.24))
                                        .symbolSize(90)
                                        .accessibilityHidden(true)
                                }
                                PointMark(x: .value(unit, x), y: .value("Balance", point.value))
                                    .foregroundStyle(series.color)
                                    .symbolSize(28)
                                    .accessibilityHidden(true)
                            }
                        }
                    } else if let active, active < series.points.count {
                        let point = series.points[active]
                        let x = Double(point.id)
                        if seriesList.count <= 5 {
                            PointMark(x: .value(unit, x), y: .value("Balance", point.value))
                                .foregroundStyle(series.color.opacity(0.24))
                                .symbolSize(90)
                                .accessibilityHidden(true)
                        }
                        PointMark(x: .value(unit, x), y: .value("Balance", point.value))
                            .foregroundStyle(series.color)
                            .symbolSize(28)
                            .accessibilityHidden(true)
                    } else if active == nil, seriesList.count <= 6, let tail = series.points.last {
                        PointMark(x: .value(unit, Double(tail.id)), y: .value("Balance", tail.value))
                            .foregroundStyle(series.color)
                            .symbolSize(20)
                            .accessibilityHidden(true)
                    }
                }
            } else {
                ForEach(samples) { point in
                    let x = Double(point.id)
                    let date = point.date.formatted(cadence == .daily ? .dateTime.month(.wide).day().year() : .dateTime.month(.wide).year())
                    if balance {
                        AreaMark(x: .value(unit, x), yStart: .value("Lower bound", bounds.lowerBound), yEnd: .value("Net worth", point.worth))
                            .foregroundStyle(LinearGradient(colors: [LedgerStyle.accent.opacity(0.18), LedgerStyle.accent.opacity(0.01)],
                                                            startPoint: .top, endPoint: .bottom))
                            .accessibilityHidden(true)
                        LineMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                            .foregroundStyle(LedgerStyle.accent)
                            .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                            .accessibilityLabel(date)
                        if let activeRange, point.id == activeRange.lowerBound || point.id == activeRange.upperBound {
                            PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                                .foregroundStyle(rangeTint.opacity(0.26))
                                .symbolSize(110)
                                .accessibilityHidden(true)
                            PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                                .foregroundStyle(rangeTint)
                                .symbolSize(34)
                                .accessibilityHidden(true)
                        } else if let active, point.id == active {
                            PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                                .foregroundStyle(LedgerStyle.accent.opacity(0.26))
                                .symbolSize(110)
                                .accessibilityHidden(true)
                            PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                                .foregroundStyle(LedgerStyle.accent)
                                .symbolSize(34)
                                .accessibilityHidden(true)
                        } else if active == nil && activeRange == nil && point.id == lastPlotted {
                            PointMark(x: .value(unit, x), y: .value("Net worth", point.worth))
                                .foregroundStyle(LedgerStyle.accent)
                                .symbolSize(24)
                                .accessibilityHidden(true)
                        }
                    } else {
                        let dimmed = if let activeRange {
                            !activeRange.contains(point.id)
                        } else {
                            active != nil && active != point.id
                        }
                        flowBars(point, x: x, halfWidth: halfWidth, unit: unit, date: date, dimmed: dimmed)
                    }
                }
            }
            if let activeRange, balance {
                let endpoints = activeRange.lowerBound == activeRange.upperBound
                    ? [activeRange.lowerBound]
                    : [activeRange.lowerBound, activeRange.upperBound]
                ForEach(endpoints, id: \.self) { endpoint in
                    RuleMark(x: .value(unit, Double(endpoint)))
                        .foregroundStyle((multi ? LedgerStyle.faint : rangeTint).opacity(0.55))
                        .lineStyle(StrokeStyle(lineWidth: 0.9))
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityLabel(
            balance
                ? (multi ? "Balances over time across \(currencies.count) currencies" : "Net worth over time")
                : (cadence == .daily ? "Income and expenses by day" : "Income and expenses by month")
        )
        .chartXScale(domain: xDomain)
        .chartYScale(domain: bounds)
        #if !os(iOS)
        .chartXSelection(value: $rawSelection)
        .onChange(of: rawSelection) { _, value in
            guard let value, visibleCount > 0 else {
                selectedIndex = nil
                return
            }
            let clamped = min(max(0, Int(value.rounded())), visibleCount - 1)
            if selectedIndex != clamped { selectedIndex = clamped }
        }
        #endif
        .onChange(of: visibleCount) { _, count in
            if count < 2 { selectedRange = nil }
        }
        .sensoryFeedback(.selection, trigger: selectedIndex) { _, next in next != nil }
        .sensoryFeedback(.selection, trigger: selectedRange) { _, next in next != nil }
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
                                || activeRange?.lowerBound == tick.index
                                || activeRange?.upperBound == tick.index
                            let estHalf = CGFloat(tick.label.count) * 3.1
                            let minX = frame.minX + estHalf
                            let maxX = max(minX, frame.maxX - estHalf)
                            let clampedX = min(max(frame.minX + x, minX), maxX)
                            Text(verbatim: tick.label)
                                .font(.system(size: 9.5, weight: isSelected ? .semibold : .regular).monospacedDigit())
                                .foregroundStyle(isSelected ? LedgerStyle.accent : LedgerStyle.faint)
                                .fixedSize()
                                .position(x: clampedX, y: frame.maxY + 9)
                                .allowsHitTesting(false)
                        }
                    }
                    #if os(iOS)
                    if visibleCount > 0 {
                        let leftPad: CGFloat = 8
                        let rightPad: CGFloat = 8
                        let hitMinX = max(0, frame.minX - leftPad)
                        let hitMaxX = min(geo.size.width, frame.maxX + rightPad)
                        let hitWidth = max(1, hitMaxX - hitMinX)
                        ChartTouchOverlay(
                            plotMinX: frame.minX - hitMinX,
                            plotWidth: max(1, frame.width),
                            allowsRange: visibleCount >= 2,
                            allowsDoubleTap: onDoubleTap != nil,
                            valueAtX: { plotX in
                                let clampedX = min(max(0, plotX), frame.width)
                                return proxy.value(atX: clampedX, as: Double.self)
                            },
                            onChange: { event in
                                switch event {
                                case .none:
                                    if selectedIndex != nil { selectedIndex = nil }
                                    if selectedRange != nil { selectedRange = nil }
                                case .single(let x):
                                    if selectedRange != nil { selectedRange = nil }
                                    let clamped = min(max(0, Int(x.rounded())), visibleCount - 1)
                                    if selectedIndex != clamped { selectedIndex = clamped }
                                case .range(let first, let second):
                                    if selectedIndex != nil { selectedIndex = nil }
                                    let resolved = StatementChartRange.resolve(first: first, second: second, count: visibleCount)
                                    if selectedRange != resolved { selectedRange = resolved }
                                case .doubleTap(let x):
                                    let clamped = min(max(0, Int(x.rounded())), visibleCount - 1)
                                    if let onDoubleTap {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        onDoubleTap(clamped)
                                    }
                                }
                            }
                        )
                        .frame(width: hitWidth, height: geo.size.height)
                        .position(x: hitMinX + hitWidth / 2, y: geo.size.height / 2)
                    }
                    #endif
                }
            }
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
        .frame(height: multi ? multiHeight : singleHeight)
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
            .accessibilityValue(amount.formatted(.currency(code: primaryCurrency)))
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

    private func collapsed(_ row: LedgerAccountTableRow) -> Bool {
        LedgerAccountTableRows.isCollapsed(row, defaults: defaults, overrides: overrides)
    }

    var body: some View {
        let rows = LedgerAccountTableRows.make(root: root, defaults: defaults, overrides: overrides)
        let multi = root.currencies.count > 1
        let currency = root.currencies.count == 1 ? root.currencies.first : preferred
        let step: CGFloat = typeSize.isAccessibilitySize ? 6 : 14

        ForEach(rows) { row in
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
                    disclosure(row, isRoot: isRoot)
                    Button { openAccount(row.node.path) } label: {
                        AccountTableLabel(row: row, sign: sign, isRoot: isRoot, preferred: currency, showCode: multi || isRoot)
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
                if isRoot && (row.node.children.isEmpty || collapsed(row)) {
                    LedgerRule()
                }
            }
            .padding(.top, isRoot ? 8 : 0)
        }
    }

    @ViewBuilder private func disclosure(_ row: LedgerAccountTableRow, isRoot: Bool) -> some View {
        let rowHeight: CGFloat = isRoot ? 33 : 30
        if row.node.children.isEmpty {
            Color.clear.frame(width: isRoot ? 4 : 18, height: 1).accessibilityHidden(true)
        } else {
            let isClosed = collapsed(row)
            Button { overrides[row.node.path] = !isClosed } label: {
                Image(systemName: isClosed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(isRoot ? LedgerStyle.muted : LedgerStyle.faint)
                    .frame(width: 18, height: rowHeight, alignment: .leading)
                    .contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(LedgerPress())
            .accessibilityLabel("\(isClosed ? "Expand" : "Collapse") \(row.label)")
            .accessibilityValue(isClosed ? "Collapsed" : "Expanded")
        }
    }
}

private struct AccountTableLabel: View {
    let row: LedgerAccountTableRow
    let sign: Decimal
    let isRoot: Bool
    let preferred: String?
    let showCode: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var node: LedgerAccountRow { row.node }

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
        nameText
            .fixedSize(horizontal: false, vertical: true)
    }

    private var nameText: Text {
        let font: Font = isRoot ? .subheadline.weight(.semibold) : .footnote.weight(node.children.isEmpty ? .regular : .medium)
        guard row.segments.count > 1 else {
            return Text(verbatim: row.segments.first ?? node.label)
                .font(font)
                .foregroundStyle(LedgerStyle.ink)
        }
        let separator = Text(verbatim: " › ")
            .font(font)
            .foregroundStyle(LedgerStyle.faint)
        var result = Text(verbatim: row.segments[0])
            .font(font)
            .foregroundStyle(LedgerStyle.ink)
        for segment in row.segments.dropFirst() {
            let part = Text(verbatim: segment)
                .font(font)
                .foregroundStyle(LedgerStyle.ink)
            result = Text("\(result)\(separator)\(part)")
        }
        return result
    }

    private var values: some View {
        let gains = node.gains.amounts(preferred: preferred)
        let gainPreview = LedgerAmountPreview.make(from: gains, maxLines: 3)
        return VStack(alignment: .trailing, spacing: 2) {
            LedgerAmounts(
                totals: node.totals.signed(sign),
                preferred: preferred,
                showCode: showCode,
                prominent: isRoot,
                maxLines: 3,
                showOverflowChevron: true
            )
            ForEach(gainPreview.visible, id: \.currency) { gain in
                LedgerGainText(gain: gain, showCode: showCode || gains.count > 1)
            }
            if gainPreview.isTruncated {
                LedgerOverflowBadge(count: gainPreview.hiddenCount)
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
        let values = row?.totals.signed(sign).amounts(preferred: preferred) ?? []
        let gains = row?.gains.amounts(preferred: preferred) ?? []

        Group {
            if values.count > 2 {
                multiCurrencySummary(values: values, gains: gains)
            } else {
                compactSummary(values: values, gains: gains)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.vertical, 10)
        .background(LedgerStyle.surface)
    }

    private var titleText: String { balance ? "Balance" : "Period total" }
    private var periodText: String { balance ? "As of \(period.end.ledgerDayLabel)" : period.activityLabel }

    private func compactSummary(values: [LedgerAmount], gains: [LedgerAmount]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    heading.fixedSize()
                    Spacer(minLength: 4)
                    compactTotals(values: values, gains: gains).fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    heading
                    compactTotals(values: values, gains: gains).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            footer
        }
    }

    private func multiCurrencySummary(values: [LedgerAmount], gains: [LedgerAmount]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    multiHeading(count: values.count).fixedSize()
                    Spacer(minLength: 4)
                    Text(periodText)
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    multiHeading(count: values.count)
                    Text(periodText)
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                }
            }
            AccountBalanceGrid(values: values)
            if !gains.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Unrealized")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(LedgerStyle.muted)
                    LedgerFlowLayout(spacing: 10, lineSpacing: 4) {
                        ForEach(gains, id: \.currency) { gain in
                            LedgerGainText(gain: gain)
                        }
                    }
                }
            }
            footer
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(titleText)
                .font(.caption.weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
                .accessibilityAddTraits(.isHeader)
            Text(periodText)
                .font(.caption2)
                .foregroundStyle(LedgerStyle.faint)
        }
    }

    private func multiHeading(count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(titleText)
                .font(.caption.weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
                .accessibilityAddTraits(.isHeader)
            Text("\(count)")
                .font(.system(.caption2, design: .monospaced).weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(LedgerStyle.inset, in: Capsule())
                .overlay(Capsule().strokeBorder(LedgerStyle.line.opacity(0.8), lineWidth: 0.5).allowsHitTesting(false))
                .accessibilityLabel("\(count) currencies")
        }
    }

    private var footer: some View {
        Text("Includes subaccounts · \(modeLabel)")
            .font(.caption2)
            .foregroundStyle(LedgerStyle.faint)
    }

    @ViewBuilder private func compactTotals(values: [LedgerAmount], gains: [LedgerAmount]) -> some View {
        if let row {
            VStack(alignment: .trailing, spacing: 2) {
                let zeroCurrency = row.currencies.count == 1 ? row.currencies.first ?? preferred : preferred
                ForEach(values.isEmpty ? [.init(number: 0, currency: zeroCurrency)] : values, id: \.currency) { value in
                    LedgerAmountText(amount: value, showCode: true, font: .headline.weight(.semibold))
                }
                ForEach(gains, id: \.currency) { gain in
                    LedgerGainText(gain: gain)
                }
            }
        } else {
            Text("—").font(.subheadline).foregroundStyle(LedgerStyle.faint)
        }
    }
}

private struct AccountBalanceGrid: View {
    var values: [LedgerAmount]
    @Environment(\.ledgerFormat) private var format
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var scale
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    private var columnCount: Int {
        if typeSize.isAccessibilitySize { return 1 }
        #if os(iOS)
        return sizeClass == .regular ? 3 : 2
        #else
        return 3
        #endif
    }

    private var hasMixedKinds: Bool {
        let hasFiat = values.contains { LedgerFormat.isMoney($0.currency) }
        let hasNonFiat = values.contains { !LedgerFormat.isMoney($0.currency) }
        return hasFiat && hasNonFiat
    }

    var body: some View {
        let columns = columnCount
        let rowCount = (values.count + columns - 1) / columns
        let mixed = hasMixedKinds
        let hairline = 1 / max(1, scale)

        VStack(spacing: 0) {
            ForEach(0..<rowCount, id: \.self) { rowIndex in
                if rowIndex > 0 {
                    LedgerRule(opacity: 0.7)
                }
                HStack(spacing: 0) {
                    ForEach(0..<columns, id: \.self) { colIndex in
                        if colIndex > 0 {
                            Rectangle()
                                .fill(LedgerStyle.line.opacity(0.7))
                                .frame(width: hairline)
                                .accessibilityHidden(true)
                        }
                        let itemIndex = rowIndex * columns + colIndex
                        if itemIndex < values.count {
                            cell(values[itemIndex], highlightFiat: mixed)
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(LedgerStyle.background, in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(LedgerStyle.line, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func cell(_ value: LedgerAmount, highlightFiat: Bool) -> some View {
        let isFiat = LedgerFormat.isMoney(value.currency)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: value.currency)
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .foregroundStyle(highlightFiat && isFiat ? LedgerStyle.accent : LedgerStyle.muted)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(format.number(value.number, currency: value.currency))
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(LedgerStyle.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .layoutPriority(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(format.amount(value))
    }
}

#if os(iOS)
private struct ChartTouchOverlay: UIViewRepresentable {
    enum Event: Equatable {
        case none
        case single(Double)
        case range(Double, Double)
        case doubleTap(Double)
    }

    let plotMinX: CGFloat
    let plotWidth: CGFloat
    let allowsRange: Bool
    let allowsDoubleTap: Bool
    let valueAtX: (CGFloat) -> Double?
    let onChange: (Event) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            plotMinX: plotMinX,
            plotWidth: plotWidth,
            allowsRange: allowsRange,
            valueAtX: valueAtX,
            onChange: onChange
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true
        view.isUserInteractionEnabled = true
        view.isAccessibilityElement = false

        let recognizer = ChartScrubGestureRecognizer()
        recognizer.allowsRange = allowsRange
        recognizer.allowsDoubleTap = allowsDoubleTap
        recognizer.delegate = context.coordinator
        recognizer.onOutput = { [weak coordinator = context.coordinator] output in
            coordinator?.handle(output)
        }
        view.addGestureRecognizer(recognizer)
        context.coordinator.recognizer = recognizer
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.plotMinX = plotMinX
        coordinator.plotWidth = plotWidth
        coordinator.allowsRange = allowsRange
        coordinator.valueAtX = valueAtX
        coordinator.onChange = onChange
        coordinator.recognizer?.allowsRange = allowsRange
        coordinator.recognizer?.allowsDoubleTap = allowsDoubleTap
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.recognizer?.cancelHoldTimer()
        coordinator.recognizer?.onOutput = nil
        coordinator.recognizer = nil
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var plotMinX: CGFloat
        var plotWidth: CGFloat
        var allowsRange: Bool
        var valueAtX: (CGFloat) -> Double?
        var onChange: (Event) -> Void
        weak var recognizer: ChartScrubGestureRecognizer?

        init(plotMinX: CGFloat, plotWidth: CGFloat, allowsRange: Bool,
             valueAtX: @escaping (CGFloat) -> Double?, onChange: @escaping (Event) -> Void) {
            self.plotMinX = plotMinX
            self.plotWidth = plotWidth
            self.allowsRange = allowsRange
            self.valueAtX = valueAtX
            self.onChange = onChange
        }

        func handle(_ output: ChartScrubGestureRecognizer.Output) {
            switch output {
            case .none:
                onChange(.none)
            case .single(let localX):
                let plotX = min(max(0, localX - plotMinX), plotWidth)
                guard let value = valueAtX(plotX) else { return }
                onChange(.single(value))
            case .range(let localX1, let localX2):
                let plotX1 = min(max(0, localX1 - plotMinX), plotWidth)
                let plotX2 = min(max(0, localX2 - plotMinX), plotWidth)
                guard let first = valueAtX(plotX1), let second = valueAtX(plotX2) else { return }
                onChange(.range(first, second))
            case .doubleTap(let localX):
                let plotX = min(max(0, localX - plotMinX), plotWidth)
                guard let value = valueAtX(plotX) else { return }
                onChange(.doubleTap(value))
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}

@MainActor
private final class ChartScrubGestureRecognizer: UIGestureRecognizer {
    enum Output {
        case none
        case single(CGFloat)
        case range(CGFloat, CGFloat)
        case doubleTap(CGFloat)
    }

    private enum Mode {
        case idle
        case pendingSingle
        case single
        case range
    }

    private static let doubleTapMaxInterval: TimeInterval = 0.35
    private static let doubleTapMaxDistance: CGFloat = 32

    var allowsRange = true
    var allowsDoubleTap = false
    var onOutput: ((Output) -> Void)?

    private var mode: Mode = .idle
    private var activeTouches: [UITouch] = []
    private var trackedPair: (UITouch, UITouch)?
    private var initialPoint: CGPoint?
    private var holdTimer: Timer?
    private var lastTap: (time: TimeInterval, point: CGPoint)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        for touch in touches where !activeTouches.contains(touch) {
            activeTouches.append(touch)
        }
        guard let view else { return }

        if mode == .range {
            return
        }
        if allowsRange && activeTouches.count >= 2 {
            cancelHoldTimer()
            lastTap = nil
            let first = activeTouches[0]
            let second = activeTouches[1]
            trackedPair = (first, second)
            mode = .range
            state = state == .possible ? .began : .changed
            onOutput?(.range(first.location(in: view).x, second.location(in: view).x))
            return
        }
        if mode == .idle, let touch = activeTouches.first {
            let point = touch.location(in: view)
            if let previous = lastTap,
               ProcessInfo.processInfo.systemUptime - previous.time > Self.doubleTapMaxInterval
                || hypot(point.x - previous.point.x, point.y - previous.point.y) > Self.doubleTapMaxDistance {
                lastTap = nil
            }
            mode = .pendingSingle
            initialPoint = point
            scheduleHoldTimer()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let view else { return }

        switch mode {
        case .idle:
            break
        case .pendingSingle:
            guard let touch = activeTouches.first, let start = initialPoint else { return }
            let current = touch.location(in: view)
            let dx = abs(current.x - start.x)
            let dy = abs(current.y - start.y)
            if dx > 6 && dx > dy * 1.15 {
                cancelHoldTimer()
                lastTap = nil
                mode = .single
                state = .began
                onOutput?(.single(current.x))
            } else if dy > 8 && dy > dx * 1.15 {
                cancelHoldTimer()
                lastTap = nil
                mode = .idle
                state = .failed
            }
        case .single:
            guard let touch = activeTouches.first else { return }
            state = .changed
            onOutput?(.single(touch.location(in: view).x))
        case .range:
            guard let pair = trackedPair else { return }
            state = .changed
            onOutput?(.range(pair.0.location(in: view).x, pair.1.location(in: view).x))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        finish(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        finish(touches, cancelled: true)
    }

    override func reset() {
        cancelHoldTimer()
        if mode == .single || mode == .range {
            onOutput?(.none)
        }
        mode = .idle
        activeTouches.removeAll()
        trackedPair = nil
        initialPoint = nil
        super.reset()
    }

    func cancelHoldTimer() {
        holdTimer?.invalidate()
        holdTimer = nil
    }

    private func scheduleHoldTimer() {
        cancelHoldTimer()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.mode == .pendingSingle,
                      self.state == .possible,
                      let view = self.view,
                      let touch = self.activeTouches.first else { return }
                self.holdTimer = nil
                self.lastTap = nil
                self.mode = .single
                self.state = .began
                self.onOutput?(.single(touch.location(in: view).x))
            }
        }
    }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        activeTouches.removeAll { touches.contains($0) }
        switch mode {
        case .range:
            guard let pair = trackedPair,
                  touches.contains(pair.0) || touches.contains(pair.1) else { return }
            cancelHoldTimer()
            lastTap = nil
            trackedPair = nil
            mode = .idle
            onOutput?(.none)
            state = cancelled ? .cancelled : .ended
        case .single:
            guard activeTouches.isEmpty else { return }
            cancelHoldTimer()
            lastTap = nil
            mode = .idle
            onOutput?(.none)
            state = cancelled ? .cancelled : .ended
        case .pendingSingle:
            guard activeTouches.isEmpty else { return }
            cancelHoldTimer()
            let start = initialPoint
            mode = .idle
            if !cancelled, allowsDoubleTap, let view, let end = touches.first?.location(in: view), let start,
               hypot(end.x - start.x, end.y - start.y) <= 8 {
                let now = ProcessInfo.processInfo.systemUptime
                if let previous = lastTap,
                   now - previous.time <= Self.doubleTapMaxInterval,
                   hypot(end.x - previous.point.x, end.y - previous.point.y) <= Self.doubleTapMaxDistance {
                    lastTap = nil
                    onOutput?(.doubleTap(end.x))
                    state = .ended
                    return
                }
                lastTap = (now, end)
            } else {
                lastTap = nil
            }
            state = .failed
        case .idle:
            break
        }
    }
}
#endif
