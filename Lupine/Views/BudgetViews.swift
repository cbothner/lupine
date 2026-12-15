import SwiftUI

struct BudgetMonthNavControl: View {
    let months: [LedgerYearMonth]
    let currentMonth: LedgerYearMonth
    @Binding var selected: LedgerYearMonth?

    private var active: LedgerYearMonth {
        if let selected, months.contains(selected) { return selected }
        return months.contains(currentMonth) ? currentMonth : (months.last ?? currentMonth)
    }

    private var currentIndex: Int? { months.firstIndex(of: active) }
    private var previousMonth: LedgerYearMonth? {
        guard let i = currentIndex, i > 0 else { return nil }
        return months[i - 1]
    }
    private var nextMonth: LedgerYearMonth? {
        guard let i = currentIndex, i + 1 < months.count else { return nil }
        return months[i + 1]
    }

    var body: some View {
        HStack(spacing: 2) {
            Button {
                guard let previousMonth else { return }
                withAnimation(.snappy(duration: 0.24)) { selected = previousMonth }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(previousMonth == nil ? LedgerStyle.faint.opacity(0.45) : LedgerStyle.muted)
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LedgerPress())
            .disabled(previousMonth == nil)
            .accessibilityLabel("Previous month")

            Menu {
                ForEach(months.reversed()) { ym in
                    Button {
                        withAnimation(.snappy(duration: 0.24)) { selected = ym }
                    } label: {
                        if ym == active { Label(ym.monthYearLabel, systemImage: "checkmark") }
                        else { Text(ym.monthYearLabel) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(active.monthYearLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LedgerStyle.ink)
                        .monospacedDigit()
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(LedgerStyle.faint)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .ledgerInlineMenu()
            .accessibilityLabel("Month: \(active.monthYearLabel)")

            Button {
                guard let nextMonth else { return }
                withAnimation(.snappy(duration: 0.24)) { selected = nextMonth }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(nextMonth == nil ? LedgerStyle.faint.opacity(0.45) : LedgerStyle.muted)
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LedgerPress())
            .disabled(nextMonth == nil)
            .accessibilityLabel("Next month")
        }
    }
}

struct BudgetSurface: View {
    let report: LedgerBudgetReport
    let document: LedgerDocument
    @Binding var selectedMonth: LedgerYearMonth?
    @Binding var selectedCurrency: String?
    let refresh: () async -> Void
    let onEdit: (LedgerBudgetEnvelope, LedgerBudgetMonth) -> Void

    private var activeMonth: LedgerYearMonth? {
        if let selectedMonth, report.monthsByKey[selectedMonth] != nil { return selectedMonth }
        return report.defaultMonth
    }

    var body: some View {
        if !report.isConfigured || report.months.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No envelope budget")
                        .font(.headline)
                        .foregroundStyle(LedgerStyle.ink)
                    Text("Add fava-envelope directives in budgets.beancount.")
                        .font(.subheadline)
                        .foregroundStyle(LedgerStyle.muted)
                }
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.top, 16)
                .frame(maxWidth: LedgerStyle.readableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await refresh() }
        } else {
            // One shared vertical ScrollView wraps the horizontal month pager so swiping left/right
            // preserves exact vertical scroll position and keeps envelope categories lined up.
            ScrollView(.vertical) {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 0) {
                        ForEach(report.months) { ym in
                            if let monthData = report.month(ym) {
                                BudgetMonthContent(
                                    month: monthData,
                                    report: report,
                                    currencies: document.budget.currencies.count > 1 ? document.budget.currencies : report.operatingCurrencies,
                                    selectedMonth: $selectedMonth,
                                    selectedCurrency: $selectedCurrency,
                                    onEdit: { onEdit($0, monthData) }
                                )
                                .containerRelativeFrame(.horizontal)
                                .id(ym)
                            }
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $selectedMonth)
                .scrollIndicators(.hidden)
                #if os(iOS)
                .sensoryFeedback(.selection, trigger: activeMonth)
                #endif
            }
            .scrollIndicators(.hidden)
            .refreshable { await refresh() }
            .onAppear {
                if selectedMonth == nil || report.monthsByKey[selectedMonth!] == nil {
                    selectedMonth = report.defaultMonth
                }
            }
        }
    }
}

private struct BudgetMonthContent: View {
    let month: LedgerBudgetMonth
    let report: LedgerBudgetReport
    let currencies: [String]
    @Binding var selectedMonth: LedgerYearMonth?
    @Binding var selectedCurrency: String?
    let onEdit: (LedgerBudgetEnvelope) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BudgetMonthSummary(
                month: month,
                report: report,
                currencies: currencies,
                selectedMonth: $selectedMonth,
                selectedCurrency: $selectedCurrency
            )

            if month.sections.isEmpty {
                LedgerRule()
                Text("No envelopes in \(month.month.monthYearLabel).")
                    .font(.footnote)
                    .foregroundStyle(LedgerStyle.muted)
                    .padding(.horizontal, LedgerStyle.margin)
                    .padding(.vertical, 18)
            } else {
                ForEach(month.sections) { section in
                    BudgetSectionBlock(
                        section: section,
                        isFirst: section.id == month.sections.first?.id,
                        primaryCurrency: report.primaryCurrency,
                        onEdit: onEdit
                    )
                }
            }
        }
        .padding(.bottom, 24)
        .frame(maxWidth: LedgerStyle.readableWidth)
        .frame(maxWidth: .infinity)
    }
}

private struct BudgetMonthSummary: View {
    let month: LedgerBudgetMonth
    let report: LedgerBudgetReport
    let currencies: [String]
    @Binding var selectedMonth: LedgerYearMonth?
    @Binding var selectedCurrency: String?
    @Environment(\.ledgerFormat) private var format

    private var primaryCurrency: String { report.primaryCurrency }
    private var tbbValue: Decimal { month.toBeBudgeted.values[primaryCurrency] ?? 0 }
    private var priorValue: Decimal { month.priorUnallocated.values[primaryCurrency] ?? 0 }
    private var incomeValue: Decimal { month.income.values[primaryCurrency] ?? 0 }
    private var allocatedValue: Decimal { month.allocated.values[primaryCurrency] ?? 0 }

    private var tbbTint: Color {
        let rounded = budgetRounded(tbbValue, currency: primaryCurrency, format: format)
        if rounded > 0 { return LedgerStyle.positive }
        if rounded < 0 { return LedgerStyle.clay }
        return LedgerStyle.ink
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("To be budgeted")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(LedgerStyle.muted)
                        if month.month != report.currentMonth, report.months.contains(report.currentMonth) {
                            jumpCurrentButton
                        }
                        if currencies.count > 1 {
                            currencyMenu
                        }
                    }
                    Spacer(minLength: 4)
                    tbbAmounts.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("To be budgeted")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(LedgerStyle.muted)
                        if month.month != report.currentMonth, report.months.contains(report.currentMonth) {
                            jumpCurrentButton
                        }
                        if currencies.count > 1 {
                            currencyMenu
                        }
                    }
                    tbbAmounts
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    summaryCell(title: "Prior", amount: priorValue,
                                tint: budgetRounded(priorValue, currency: primaryCurrency, format: format) < 0 ? LedgerStyle.clay : LedgerStyle.ink,
                                alignment: .leading)
                    summaryCell(title: "Income", amount: incomeValue, tint: LedgerStyle.ink, alignment: .leading)
                    Spacer(minLength: 4)
                    summaryCell(title: "Allocated", amount: allocatedValue, tint: LedgerStyle.ink, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 4) {
                    summaryRow(title: "Prior", amount: priorValue,
                               tint: budgetRounded(priorValue, currency: primaryCurrency, format: format) < 0 ? LedgerStyle.clay : LedgerStyle.ink)
                    summaryRow(title: "Income", amount: incomeValue, tint: LedgerStyle.ink)
                    summaryRow(title: "Allocated", amount: allocatedValue, tint: LedgerStyle.ink)
                }
            }

            if let issue = report.errors.first {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(LedgerStyle.clay)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var jumpCurrentButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.24)) { selectedMonth = report.currentMonth }
        } label: {
            Text(report.currentMonth.shortMonthLabel)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(LedgerStyle.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(LedgerStyle.accentTint, in: Capsule())
                .contentShape(Rectangle().inset(by: -6))
        }
        .buttonStyle(LedgerPress())
        .accessibilityLabel("Jump to \(report.currentMonth.monthYearLabel)")
    }

    private var currencyMenu: some View {
        Menu {
            ForEach(currencies, id: \.self) { code in
                Button { selectedCurrency = code } label: {
                    if code == primaryCurrency { Label(code, systemImage: "checkmark") }
                    else { Text(verbatim: code) }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(verbatim: primaryCurrency).font(.system(.caption2, design: .monospaced).weight(.semibold))
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
            }
            .foregroundStyle(LedgerStyle.accent)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(LedgerStyle.inset, in: Capsule())
        }
        .ledgerInlineMenu()
    }

    private var tbbAmounts: some View {
        let items = month.toBeBudgeted.amounts(preferred: primaryCurrency)
        return VStack(alignment: .trailing, spacing: 1) {
            if items.isEmpty {
                LedgerAmountText(amount: .init(number: 0, currency: primaryCurrency), showCode: true,
                                 tint: tbbTint, font: .title3.weight(.semibold))
            } else {
                ForEach(items, id: \.currency) { item in
                    LedgerAmountText(amount: item, showCode: true,
                                     tint: item.currency == primaryCurrency ? tbbTint : (item.number < 0 ? LedgerStyle.clay : LedgerStyle.positive),
                                     font: .title3.weight(.semibold))
                }
            }
        }
    }

    private func summaryCell(title: String, amount: Decimal, tint: Color, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
            LedgerAmountText(amount: .init(number: amount, currency: primaryCurrency), showCode: false,
                             tint: tint, font: .footnote.weight(.semibold))
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }

    private func summaryRow(title: String, amount: Decimal, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(LedgerStyle.muted)
            Spacer(minLength: 4)
            LedgerAmountText(amount: .init(number: amount, currency: primaryCurrency), showCode: true,
                             tint: tint, font: .footnote.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }
}

private struct BudgetSectionBlock: View {
    let section: LedgerBudgetSection
    let isFirst: Bool
    let primaryCurrency: String
    let onEdit: (LedgerBudgetEnvelope) -> Void
    @Environment(\.ledgerFormat) private var format
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            LedgerRule()
            VStack(spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: section.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(LedgerStyle.ink)
                    Spacer(minLength: 4)
                    sectionBalance
                }
                if !typeSize.isAccessibilitySize {
                    HStack(spacing: 6) {
                        Text("Carryover").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Allocated").frame(maxWidth: .infinity, alignment: .trailing)
                        Text("Activity").frame(maxWidth: .infinity, alignment: .trailing)
                        Text("Balance").frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(LedgerStyle.faint)
                    .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.top, 7)
            .padding(.bottom, 6)
            .background(LedgerStyle.surface)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            LedgerRule()

            ForEach(section.envelopes) { envelope in
                Button { onEdit(envelope) } label: {
                    BudgetEnvelopeRow(envelope: envelope, primaryCurrency: primaryCurrency)
                }
                .buttonStyle(LedgerPress())
                .accessibilityHint("Edit allocation")
                if envelope.id != section.envelopes.last?.id {
                    LedgerRule(opacity: 0.7).padding(.leading, LedgerStyle.margin)
                }
            }
        }
        .padding(.top, isFirst ? 0 : 8)
    }

    private var sectionBalance: some View {
        let amount = section.balance.values[primaryCurrency] ?? 0
        let rounded = budgetRounded(amount, currency: primaryCurrency, format: format)
        let tint: Color = rounded < 0
            ? (section.category == .assets ? LedgerStyle.accent : LedgerStyle.clay)
            : (rounded > 0 ? LedgerStyle.positive : LedgerStyle.muted)
        return LedgerAmountText(amount: .init(number: amount, currency: primaryCurrency), showCode: false,
                                tint: tint, font: .footnote.weight(.semibold))
    }
}

private struct BudgetEnvelopeRow: View {
    let envelope: LedgerBudgetEnvelope
    let primaryCurrency: String
    @Environment(\.ledgerFormat) private var format
    @Environment(\.dynamicTypeSize) private var typeSize

    private var primaryBalance: Decimal {
        budgetRounded(envelope.balance.values[primaryCurrency] ?? 0, currency: primaryCurrency, format: format)
    }

    private var isOverspent: Bool {
        envelope.category != .assets && primaryBalance < 0
    }

    private var balanceTint: Color {
        if primaryBalance > 0 { return LedgerStyle.positive }
        if primaryBalance < 0 { return envelope.category == .assets ? LedgerStyle.accent : LedgerStyle.clay }
        return LedgerStyle.muted
    }

    private var carryoverTint: Color {
        let value = budgetRounded(envelope.carryover.values[primaryCurrency] ?? 0, currency: primaryCurrency, format: format)
        if value < 0 { return LedgerStyle.clay }
        if value > 0 { return LedgerStyle.muted }
        return LedgerStyle.faint
    }

    private var allocatedTint: Color {
        let value = budgetRounded(envelope.allocated.values[primaryCurrency] ?? 0, currency: primaryCurrency, format: format)
        if value == 0 { return LedgerStyle.faint }
        return LedgerStyle.ink
    }

    private var activityTint: Color {
        let value = budgetRounded(envelope.activity.values[primaryCurrency] ?? 0, currency: primaryCurrency, format: format)
        return value == 0 ? LedgerStyle.faint : LedgerStyle.muted
    }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                accessibilityLayout
            } else {
                compactLayout
            }
        }
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .background(LedgerStyle.background)
        .overlay(alignment: .leading) {
            if isOverspent {
                Rectangle()
                    .fill(LedgerStyle.clay)
                    .frame(width: 2.5)
                    .padding(.vertical, 6)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var compactLayout: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                nameText
                    .lineLimit(1)
                    .truncationMode(.tail)
                if envelope.scheduledCount > 0 { scheduledBadge }
                Spacer(minLength: 0)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                metricCell(envelope.carryover, dashWhenZero: true, signed: false, tint: carryoverTint, weight: .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
                metricCell(envelope.allocated, dashWhenZero: envelope.isAuto || !envelope.hasExplicitAllocation,
                           signed: true, tint: allocatedTint, weight: .medium)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                metricCell(envelope.activity, dashWhenZero: true, signed: false, tint: activityTint, weight: .regular)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                balanceCell
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var accessibilityLayout: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                nameText
                if envelope.scheduledCount > 0 { scheduledBadge }
            }
            labeledRow("Carryover", totals: envelope.carryover, dashWhenZero: true, signed: false, tint: carryoverTint, weight: .regular)
            labeledRow("Allocated", totals: envelope.allocated, dashWhenZero: envelope.isAuto || !envelope.hasExplicitAllocation,
                       signed: true, tint: allocatedTint, weight: .medium)
            labeledRow("Activity", totals: envelope.activity, dashWhenZero: true, signed: false, tint: activityTint, weight: .regular)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Balance").font(.caption).foregroundStyle(LedgerStyle.muted)
                Spacer(minLength: 4)
                balanceCell
            }
        }
    }

    private var nameText: Text {
        if let parent = envelope.parentLabel {
            let prefix = Text(verbatim: parent + " · ")
                .font(.footnote)
                .foregroundStyle(LedgerStyle.muted)
            let leaf = Text(verbatim: envelope.leafLabel)
                .font(.footnote.weight(.medium))
                .foregroundStyle(LedgerStyle.ink)
            return Text("\(prefix)\(leaf)")
        } else {
            return Text(verbatim: envelope.leafLabel)
                .font(.footnote.weight(.medium))
                .foregroundStyle(LedgerStyle.ink)
        }
    }

    private var scheduledBadge: some View {
        Text(verbatim: "\(envelope.scheduledCount)X")
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundStyle(LedgerStyle.muted)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }

    private var balanceCell: some View {
        let items = envelope.balance.amounts(preferred: primaryCurrency)
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            if envelope.isAuto {
                Image(systemName: "sparkles")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(LedgerStyle.accent)
                    .accessibilityHidden(true)
            }
            if items.isEmpty {
                Text(format.number(0, currency: primaryCurrency))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(balanceTint)
                    .lineLimit(1)
            } else if items.count == 1, let only = items.first, only.currency == primaryCurrency {
                Text(format.number(only.number, currency: primaryCurrency))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(balanceTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            } else {
                VStack(alignment: .trailing, spacing: 1) {
                    ForEach(items, id: \.currency) { item in
                        LedgerAmountText(amount: item, showCode: true, tint: balanceTint, font: .caption.weight(.semibold))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func metricCell(_ totals: LedgerTotals, dashWhenZero: Bool, signed: Bool, tint: Color, weight: Font.Weight) -> some View {
        let items = totals.amounts(preferred: primaryCurrency)
        if items.isEmpty {
            Text(dashWhenZero ? "—" : format.number(0, currency: primaryCurrency))
                .font(.caption.weight(weight))
                .monospacedDigit()
                .foregroundStyle(LedgerStyle.faint)
                .lineLimit(1)
        } else if items.count == 1, let only = items.first, only.currency == primaryCurrency {
            let rounded = budgetRounded(only.number, currency: primaryCurrency, format: format)
            if dashWhenZero && rounded == 0 {
                Text("—")
                    .font(.caption.weight(weight))
                    .foregroundStyle(LedgerStyle.faint)
                    .lineLimit(1)
            } else {
                Text(format.number(only.number, currency: primaryCurrency, signed: signed && rounded != 0))
                    .font(.caption.weight(weight))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
        } else {
            VStack(alignment: .trailing, spacing: 1) {
                ForEach(items, id: \.currency) { item in
                    LedgerAmountText(amount: item, showCode: true, signed: signed, tint: tint, font: .caption.weight(weight))
                }
            }
        }
    }

    private func labeledRow(_ title: String, totals: LedgerTotals, dashWhenZero: Bool, signed: Bool, tint: Color, weight: Font.Weight) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(LedgerStyle.muted)
            Spacer(minLength: 4)
            metricCell(totals, dashWhenZero: dashWhenZero, signed: signed, tint: tint, weight: weight)
        }
    }

    private var accessibilitySummary: String {
        func spoken(_ totals: LedgerTotals) -> String {
            let items = totals.amounts(preferred: primaryCurrency)
            if items.isEmpty { return format.amount(.init(number: 0, currency: primaryCurrency)) }
            return items.map { format.amount($0) }.joined(separator: ", ")
        }
        let mode = envelope.isAuto ? ", Auto" : ""
        return "\(envelope.displayName)\(mode), Carryover \(spoken(envelope.carryover)), Allocated \(spoken(envelope.allocated)), Activity \(spoken(envelope.activity)), Balance \(spoken(envelope.balance))"
    }
}

// MARK: - Allocation Editor Sheet

struct BudgetAllocationSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case fixed = "Fixed", auto = "Auto"
        var id: Self { self }
    }

    let envelope: LedgerBudgetEnvelope
    let month: LedgerBudgetMonth
    let report: LedgerBudgetReport
    let document: LedgerDocument
    let today: Date
    let isSample: Bool
    let canWrite: Bool
    let save: (LedgerFiles.Change) async throws -> Void

    private var account: String { envelope.account }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.ledgerFormat) private var format
    @FocusState private var amountFocused: Bool

    @State private var mode: Mode
    @State private var negative: Bool
    @State private var amountText: String
    @State private var currency: String
    @State private var scope: LedgerBudgetEditScope
    @State private var saving = false
    @State private var error: String?
    private enum TransactionSheetKind: Identifiable {
        case view(LedgerTransaction)
        case duplicate(LedgerTransaction)

        var id: String {
            switch self {
            case .view(let tx): tx.id
            case .duplicate(let tx): "duplicate:\(tx.id)"
            }
        }
    }

    @State private var presentedTransaction: TransactionSheetKind?

    private let initialMode: Mode
    private let initialNegative: Bool
    private let initialAmount: Decimal?
    private let initialCurrency: String
    private let initialScope: LedgerBudgetEditScope
    private let showScopePicker: Bool
    private let currencies: [String]

    init(envelope: LedgerBudgetEnvelope, month: LedgerBudgetMonth, report: LedgerBudgetReport,
         document: LedgerDocument, today: Date, isSample: Bool, canWrite: Bool,
         save: @escaping (LedgerFiles.Change) async throws -> Void) {
        self.envelope = envelope
        self.month = month
        self.report = report
        self.document = document
        self.today = today
        self.isSample = isSample
        self.canWrite = canWrite
        self.save = save

        let sep = Locale.current.decimalSeparator ?? "."
        let primary = report.primaryCurrency
        let currentExplicit = envelope.explicitAllocation
        let startMode: Mode = envelope.isAuto ? .auto : .fixed
        let startCurrency = currentExplicit?.currency ?? primary
        let startNumber = currentExplicit?.number ?? envelope.allocated.values[startCurrency]
        let startNeg = (startNumber ?? 0) < 0

        let startText: String
        if let startNumber, startMode == .fixed {
            let absValue = abs(startNumber)
            if absValue == 0 && !envelope.hasExplicitAllocation {
                startText = ""
            } else {
                let places = max(0, -absValue.exponent)
                let minPlaces = places > 0 ? max(2, places) : 0
                let style = Decimal.FormatStyle.number
                    .grouping(.never)
                    .precision(.fractionLength(minPlaces...max(minPlaces, places)))
                    .locale(Locale(identifier: "en_US_POSIX"))
                startText = absValue.formatted(style).replacingOccurrences(of: ".", with: sep)
            }
        } else {
            startText = ""
        }

        let isCurrentOrFuture = month.month >= report.currentMonth
        let differsNext = isCurrentOrFuture && LedgerBudgetEditor.nextMonthDiffers(
            account: envelope.account, month: month.month, in: document, today: today
        )
        let defaultScope: LedgerBudgetEditScope = isCurrentOrFuture ? (differsNext ? .singleMonth : .ongoing) : .singleMonth

        var codes = report.operatingCurrencies
        if !codes.contains(startCurrency) { codes.insert(startCurrency, at: 0) }
        self.currencies = codes

        self.initialMode = startMode
        self.initialNegative = startNeg
        self.initialAmount = startNumber
        self.initialCurrency = startCurrency
        self.initialScope = defaultScope
        self.showScopePicker = isCurrentOrFuture

        _mode = State(initialValue: startMode)
        _negative = State(initialValue: startNeg)
        _amountText = State(initialValue: startText)
        _currency = State(initialValue: startCurrency)
        _scope = State(initialValue: defaultScope)
    }

    private var decimalSeparator: String { Locale.current.decimalSeparator ?? "." }

    private var parsedFixedNumber: Decimal? {
        let trimmed = amountText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        let normalized = trimmed
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: "")
            .replacingOccurrences(of: decimalSeparator, with: ".")
        guard let value = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN, value >= 0 else { return nil }
        return negative && value != 0 ? -value : value
    }

    private var carryoverPrimary: Decimal {
        envelope.carryover.values[report.primaryCurrency] ?? 0
    }

    private var activityPrimary: Decimal {
        envelope.activity.values[report.primaryCurrency] ?? 0
    }

    private var existingAllocatedPrimary: Decimal {
        envelope.allocated.values[report.primaryCurrency] ?? 0
    }

    private var projectedAllocatedPrimary: Decimal {
        switch mode {
        case .auto:
            return -(carryoverPrimary + activityPrimary)
        case .fixed:
            guard let value = parsedFixedNumber else { return 0 }
            if currency == report.primaryCurrency { return value }
            var book = LedgerPriceBook(prices: document.prices, operating: report.operatingCurrencies)
            if let rate = book.rate(currency, report.primaryCurrency, on: month.month.lastDay) {
                return value * rate
            }
            return value
        }
    }

    private var projectedBalancePrimary: Decimal {
        mode == .auto ? 0 : carryoverPrimary + projectedAllocatedPrimary + activityPrimary
    }

    private var projectedTBBPrimary: Decimal {
        let currentTBB = month.toBeBudgeted.values[report.primaryCurrency] ?? 0
        return currentTBB + existingAllocatedPrimary - projectedAllocatedPrimary
    }

    private var hasChanged: Bool {
        if mode != initialMode { return true }
        if scope == .ongoing && initialScope == .singleMonth { return true }
        if mode == .fixed {
            if currency != initialCurrency { return true }
            let current = parsedFixedNumber
            let prev = initialAmount ?? 0
            if current != prev { return true }
            if !envelope.hasExplicitAllocation { return true }
        }
        return false
    }

    private var canSubmit: Bool {
        guard canWrite, !saving, report.budgetFile != nil else { return false }
        if mode == .fixed && parsedFixedNumber == nil { return false }
        return hasChanged
    }

    private var targetFileLabel: String {
        isSample ? "Sample ledger" : (report.budgetFile ?? "budgets.beancount")
    }

    var body: some View {
        NavigationStack {
            editorContent
                .navigationDestination(for: String.self) { _ in
                    EnvelopeTransactionsView(
                        envelope: envelope,
                        month: month.month,
                        today: today,
                        preferredCurrency: report.primaryCurrency,
                        canWrite: canWrite,
                        open: { presentedTransaction = .view($0) },
                        duplicate: { presentedTransaction = .duplicate($0) }
                    )
                }
        }
        .tint(LedgerStyle.accent)
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(saving)
        .sheet(item: $presentedTransaction) { item in
            switch item {
            case .view(let tx):
                TransactionSheet(transaction: tx, document: document, sample: isSample, canWrite: canWrite, save: save)
                    .environment(\.ledgerFormat, format)
            case .duplicate(let tx):
                TransactionForm(document: document, sample: isSample, duplicating: tx, today: today, save: save)
                    .environment(\.ledgerFormat, format)
            }
        }
    }

    private var editorContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                controlsPanel
                impactPanel
                if let error {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill").font(.caption)
                        Text(error).font(.footnote)
                    }
                    .foregroundStyle(LedgerStyle.clay)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LedgerStyle.peach, in: RoundedRectangle(cornerRadius: 8))
                }
                if !envelope.transactions.isEmpty {
                    activityLink(envelope)
                }
                destinationFooter
            }
            .padding(LedgerStyle.margin)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        #if os(iOS)
        .safeAreaInset(edge: .bottom, spacing: 0) { keyboardBar }
        .task {
            guard mode == .fixed else { return }
            try? await Task.sleep(for: .milliseconds(320))
            if !Task.isCancelled && mode == .fixed { amountFocused = true }
        }
        #endif
        .foregroundStyle(LedgerStyle.ink)
        .background(LedgerStyle.background.ignoresSafeArea())
        .ledgerNavigationTitle("Allocation")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.disabled(saving)
            }
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView() }
                else { Button("Save", action: submit).fontWeight(.semibold).disabled(!canSubmit) }
            }
        }
        .disabled(saving)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: envelope.displayName)
                    .font(.headline)
                    .foregroundStyle(LedgerStyle.ink)
                Spacer(minLength: 4)
                Text(month.month.monthYearLabel)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(LedgerStyle.muted)
                    .monospacedDigit()
            }
            LedgerAccountPath(path: account)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(LedgerStyle.faint)
        }
    }

    private var controlsPanel: some View {
        VStack(spacing: 0) {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(10)
            .onChange(of: mode) { _, next in
                if next == .auto { amountFocused = false }
                else { amountFocused = true }
            }

            if mode == .fixed {
                LedgerRule()
                HStack(spacing: 10) {
                    Button {
                        negative.toggle()
                    } label: {
                        Text(verbatim: negative ? "−" : "+")
                            .font(.subheadline.weight(.semibold).monospaced())
                            .foregroundStyle(negative ? LedgerStyle.clay : LedgerStyle.positive)
                            .frame(width: 30, height: 28)
                            .background(negative ? LedgerStyle.peach : LedgerStyle.mint, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle().inset(by: -6))
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityLabel(negative ? "Negative allocation" : "Positive allocation")

                    TextField("0.00", text: $amountText)
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .focused($amountFocused)
                        .budgetDecimalInput()
                        .submitLabel(.done)
                        .onSubmit { if canSubmit { submit() } }
                        .onChange(of: amountText) { _, new in
                            if let sign = new.first, ["-", "−", "+"].contains(sign) {
                                negative = sign != "+"
                                amountText = String(new.dropFirst())
                            }
                        }
                        .accessibilityLabel("Fixed allocation amount")

                    if currencies.count > 1 {
                        Menu {
                            Picker("Currency", selection: $currency) {
                                ForEach(currencies, id: \.self) { Text(verbatim: $0).tag($0) }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(verbatim: currency).font(.system(.caption, design: .monospaced).weight(.medium))
                                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).foregroundStyle(LedgerStyle.faint)
                            }
                            .foregroundStyle(LedgerStyle.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .ledgerInlineMenu()
                    } else {
                        Text(verbatim: currency)
                            .font(.system(.caption, design: .monospaced).weight(.medium))
                            .foregroundStyle(LedgerStyle.muted)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            } else {
                LedgerRule()
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Computed")
                        .font(.footnote)
                        .foregroundStyle(LedgerStyle.muted)
                    Spacer(minLength: 4)
                    LedgerAmountText(amount: .init(number: projectedAllocatedPrimary, currency: report.primaryCurrency),
                                     showCode: true, signed: projectedAllocatedPrimary != 0,
                                     tint: LedgerStyle.ink, font: .subheadline.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            if showScopePicker {
                LedgerRule()
                let short = month.month.shortMonthLabel
                Picker("Scope", selection: $scope) {
                    Text("\(short) only").tag(LedgerBudgetEditScope.singleMonth)
                    Text("\(short) & future").tag(LedgerBudgetEditScope.ongoing)
                }
                .pickerStyle(.segmented)
                .padding(10)
            }
        }
        .ledgerPanel(radius: 10)
    }

    private var impactPanel: some View {
        let code = report.primaryCurrency
        let balRounded = budgetRounded(projectedBalancePrimary, currency: code, format: format)
        let isAsset = (envelope.category ?? document.category(of: account)) == .assets
        let balTint: Color = balRounded > 0 ? LedgerStyle.positive : (balRounded < 0 ? (isAsset ? LedgerStyle.accent : LedgerStyle.clay) : LedgerStyle.muted)
        let tbbRounded = budgetRounded(projectedTBBPrimary, currency: code, format: format)
        let tbbTint: Color = tbbRounded > 0 ? LedgerStyle.positive : (tbbRounded < 0 ? LedgerStyle.clay : LedgerStyle.ink)

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                impactCell("Carryover", value: carryoverPrimary,
                           tint: budgetRounded(carryoverPrimary, currency: code, format: format) < 0 ? LedgerStyle.clay : LedgerStyle.muted,
                           alignment: .leading)
                impactCell("Activity", value: activityPrimary, tint: LedgerStyle.muted, alignment: .leading)
                Spacer(minLength: 4)
                impactCell("Balance", value: projectedBalancePrimary, tint: balTint, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            LedgerRule()

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("To be budgeted")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(LedgerStyle.muted)
                Spacer(minLength: 4)
                LedgerAmountText(amount: .init(number: projectedTBBPrimary, currency: code), showCode: true,
                                 tint: tbbTint, font: .footnote.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .ledgerPanel(radius: 10)
    }

    private func impactCell(_ title: String, value: Decimal, tint: Color, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(LedgerStyle.faint)
            LedgerAmountText(amount: .init(number: value, currency: report.primaryCurrency), showCode: false,
                             tint: tint, font: .footnote.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }

    private func activityLink(_ envelope: LedgerBudgetEnvelope) -> some View {
        NavigationLink(value: "transactions") {
            HStack(spacing: 8) {
                Text("Activity")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(LedgerStyle.ink)
                Text("\(envelope.transactions.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(LedgerStyle.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(LedgerStyle.inset, in: Capsule())
                Spacer(minLength: 4)
                LedgerAmounts(totals: envelope.activity, preferred: report.primaryCurrency, showCode: true, tint: LedgerStyle.muted)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(LedgerStyle.faint)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .ledgerPanel(radius: 10)
        }
        .buttonStyle(LedgerPress())
    }

    private var destinationFooter: some View {
        HStack(spacing: 6) {
            Image(systemName: isSample ? "book.closed" : "doc.text").accessibilityHidden(true)
            Text(verbatim: targetFileLabel)
        }
        .font(.system(.caption2, design: .monospaced))
        .foregroundStyle(LedgerStyle.faint)
        .padding(.leading, 2)
    }

    #if os(iOS)
    @ViewBuilder private var keyboardBar: some View {
        if amountFocused && mode == .fixed {
            let neededToZero = -(carryoverPrimary + activityPrimary)
            HStack(spacing: 10) {
                Button { amountFocused = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(minWidth: 44, minHeight: 40).contentShape(Rectangle())
                }
                .accessibilityLabel("Hide keyboard")

                if neededToZero != 0 && currency == report.primaryCurrency {
                    Button {
                        negative = neededToZero < 0
                        let absVal = abs(neededToZero)
                        let places = max(2, -absVal.exponent)
                        let style = Decimal.FormatStyle.number
                            .grouping(.never)
                            .precision(.fractionLength(places))
                            .locale(Locale(identifier: "en_US_POSIX"))
                        amountText = absVal.formatted(style).replacingOccurrences(of: ".", with: decimalSeparator)
                    } label: {
                        Text("Zero balance")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(LedgerStyle.accent)
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .background(LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 6))
                    }
                }

                Spacer()

                Button { negative.toggle() } label: {
                    Text(verbatim: negative ? "− / +" : "+ / −")
                        .font(.footnote.weight(.medium).monospaced())
                        .foregroundStyle(LedgerStyle.ink)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                }
                .accessibilityLabel("Toggle sign")

                Button("Done") { amountFocused = false }
                    .fontWeight(.semibold)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 40)
            }
            .font(.subheadline)
            .foregroundStyle(LedgerStyle.accent)
            .buttonStyle(LedgerPress())
            .padding(.horizontal, LedgerStyle.margin)
            .background(.bar)
            .overlay(alignment: .top) { LedgerRule() }
        }
    }
    #endif

    private func submit() {
        guard canSubmit, let path = report.budgetFile else { return }
        let allocation: LedgerBudgetAllocation
        switch mode {
        case .auto:
            allocation = .auto
        case .fixed:
            guard let number = parsedFixedNumber else { return }
            allocation = .fixed(.init(number: number, currency: currency))
        }
        let edit = LedgerBudgetEdit(path: path, account: account, month: month.month, scope: scope, allocation: allocation)
        amountFocused = false
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await save(.editBudget(edit))
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Envelope Activity Drilldown

private struct EnvelopeTransactionsView: View {
    let envelope: LedgerBudgetEnvelope
    let month: LedgerYearMonth
    let today: Date
    let preferredCurrency: String
    let canWrite: Bool
    let open: (LedgerTransaction) -> Void
    let duplicate: (LedgerTransaction) -> Void

    private var days: [LedgerJournalDay] {
        var result: [LedgerJournalDay] = []
        for item in envelope.transactions {
            let tx = item.transaction
            let amounts = item.amount.amounts(preferred: preferredCurrency)
            let summary = amounts.count == 1 ? amounts.first : nil
            if result.last?.date != tx.date {
                result.append(LedgerJournalDay(date: tx.date, rows: []))
            }
            result[result.count - 1].rows.append(
                LedgerJournalRow(transaction: tx, summary: summary, scopedTotals: item.amount)
            )
        }
        return result
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack {
                    LedgerAccountPath(path: envelope.mappedAccounts.joined(separator: ", "))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(LedgerStyle.muted)
                    Spacer(minLength: 4)
                    Text(month.monthYearLabel)
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.faint)
                }
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 6)

                LedgerRegister(
                    days: days,
                    today: today,
                    account: envelope.mappedAccounts.count == 1 ? envelope.mappedAccounts.first : nil,
                    focusedAccounts: Set(envelope.mappedAccounts),
                    preferredCurrency: preferredCurrency,
                    useRowSummary: true,
                    canWrite: canWrite,
                    open: open,
                    duplicate: duplicate
                )
            }
            .padding(.bottom, 24)
            .frame(maxWidth: LedgerStyle.readableWidth)
            .frame(maxWidth: .infinity)
        }
        .background(LedgerStyle.background.ignoresSafeArea())
        .ledgerNavigationTitle(envelope.leafLabel)
    }
}

// MARK: - Formatting & Rounding Helpers

private func budgetRounded(_ value: Decimal, currency: String, format: LedgerFormat) -> Decimal {
    let places = format.places[currency] ?? format.places["*"] ?? (LedgerFormat.isMoney(currency) ? 2 : 10)
    var source = value
    var result = Decimal()
    NSDecimalRound(&result, &source, places, .bankers)
    return result
}

extension LedgerYearMonth {
    var monthYearLabel: String {
        firstDay.formatted(.dateTime.month(.abbreviated).year())
    }

    var shortMonthLabel: String {
        firstDay.formatted(.dateTime.month(.abbreviated))
    }
}

private extension View {
    func budgetDecimalInput() -> some View {
        #if os(iOS)
        keyboardType(.decimalPad)
        #else
        self
        #endif
    }
}
