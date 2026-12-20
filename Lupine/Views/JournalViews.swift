import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Journal and account activity use the same compact double-entry register.
struct LedgerRegister: View {
    var days: [LedgerJournalDay]
    var today: Date
    var account: String? = nil
    var focusedAccounts: Set<String>? = nil
    var preferredCurrency: String? = nil
    var useRowSummary: Bool = false
    var bounded: Bool = true
    var canWrite: Bool
    var highlightedTransactionID: String? = nil
    var highlightedDate: Date? = nil
    var open: (LedgerTransaction) -> Void
    var jumpToAccount: ((String, LedgerTransaction) -> Void)? = nil
    var duplicate: ((LedgerTransaction) -> Void)? = nil

    var body: some View {
        if days.isEmpty {
            Text(emptyMessage)
                .font(.footnote)
                .foregroundStyle(LedgerStyle.muted)
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 20)
        }
        ForEach(days) { day in
            VStack(alignment: .leading, spacing: 0) {
                dateHeading(day.date)
                ForEach(day.rows) { row in
                    let jumpTargets = jumpToAccount == nil
                        ? []
                        : LedgerRegisterJumpTargets.accounts(for: row.transaction, currentAccount: account)
                    let onDuplicate: (() -> Void)? = if canWrite, let duplicate {
                        { duplicate(row.transaction) }
                    } else {
                        nil
                    }
                    let onJump: ((String) -> Void)? = if let jumpToAccount, !jumpTargets.isEmpty {
                        { target in jumpToAccount(target, row.transaction) }
                    } else {
                        nil
                    }
                    let entry = JournalEntryView(row: row, account: account, focusedAccounts: focusedAccounts,
                                                 preferredCurrency: preferredCurrency, useRowSummary: useRowSummary,
                                                 highlighted: highlightedTransactionID == row.transaction.id)
                    Group {
                        if onJump != nil || onDuplicate != nil {
                            RegisterContextMenuRow(
                                targets: jumpTargets,
                                entry: entry,
                                onTap: { open(row.transaction) },
                                onJump: onJump,
                                onDuplicate: onDuplicate
                            )
                            .accessibilityAddTraits(.isButton)
                        } else {
                            Button { open(row.transaction) } label: {
                                entry
                            }
                            .buttonStyle(LedgerPress())
                        }
                    }
                    .id(row.id)
                    .accessibilityHint(canWrite && row.transaction.source != nil ? "Opens transaction details, where you can edit it." : "Opens transaction details.")
                    .accessibilityInputLabels(["Open \(row.transaction.headline)"])
                    .accessibilityAction(named: Text("Open transaction")) { open(row.transaction) }
                    .accessibilityActions {
                        if let onDuplicate {
                            Button("Duplicate transaction", action: onDuplicate)
                        }
                    }
                    if row.id != day.rows.last?.id {
                        LedgerRule(opacity: 0.7).padding(.leading, LedgerStyle.margin)
                    }
                }
                if !day.assertions.isEmpty {
                    BalanceAssertionGroupView(assertions: day.assertions, afterTransactions: !day.rows.isEmpty)
                }
            }
            .id(day.date)
        }
    }

    private func dateHeading(_ date: Date) -> some View {
        let dateStyle = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let showYear = !LedgerDates.calendar.isDate(date, equalTo: today, toGranularity: .year)
        let highlighted = highlightedDate == date
        return VStack(spacing: 0) {
            LedgerRule()
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(date.formatted(showYear ? dateStyle.year() : dateStyle))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(highlighted ? LedgerStyle.accent : LedgerStyle.ink)
                Text(date.formatted(.dateTime.weekday(.abbreviated)))
                    .font(.caption)
                    .foregroundStyle(highlighted ? LedgerStyle.accent.opacity(0.8) : LedgerStyle.faint)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.vertical, 5)
            .background {
                LedgerStyle.surface
                if highlighted {
                    LedgerStyle.accent.opacity(0.14)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(date.formatted(.dateTime.weekday(.wide).year().month(.wide).day()))
            .accessibilityAddTraits(.isHeader)
            LedgerRule()
        }
    }

    private var emptyMessage: String {
        if account == nil {
            return bounded ? "No transactions in this period." : "No transactions."
        }
        return bounded ? "No activity for this account in this period." : "No activity for this account."
    }
}

private struct BalanceAssertionGroupView: View {
    let assertions: [LedgerBalanceAssertion]
    var afterTransactions: Bool

    private var failedCount: Int { assertions.reduce(0) { $0 + ($1.passed ? 0 : 1) } }
    private var hasFailure: Bool { failedCount > 0 }
    private var hasMixedStatus: Bool { failedCount > 0 && failedCount < assertions.count }

    private var lineColor: Color { hasFailure ? LedgerStyle.clay : LedgerStyle.balanceAccent }
    private var badgeInk: Color { hasFailure ? LedgerStyle.clay : LedgerStyle.positive }
    private var badgeFill: Color { hasFailure ? LedgerStyle.peach : LedgerStyle.mint }

    private var headerTitle: String {
        if failedCount == 0 {
            return assertions.count == 1 ? "Balance assertion" : "Balance assertions"
        }
        if assertions.count == 1 {
            return "Balance assertion failed"
        }
        if failedCount == assertions.count {
            return "Balance assertions failed"
        }
        return "\(failedCount) of \(assertions.count) assertions failed"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(lineColor)
                    .frame(height: 2)
                    .accessibilityHidden(true)

                HStack(spacing: 4) {
                    Image(systemName: hasFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(headerTitle)
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(badgeInk)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(badgeFill, in: Capsule())
                .overlay(Capsule().strokeBorder(lineColor, lineWidth: 1))
                .padding(.leading, 12)
                .accessibilityAddTraits(.isHeader)
            }
            .padding(.bottom, 7)

            ForEach(Array(assertions.enumerated()), id: \.element.id) { index, assertion in
                if index > 0 {
                    LedgerRule(opacity: 0.55)
                        .padding(.vertical, 6)
                }
                BalanceAssertionRow(assertion: assertion, showStatusIcon: hasMixedStatus)
            }
        }
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.top, afterTransactions ? 2 : 10)
        .padding(.bottom, 9)
    }
}

private struct BalanceAssertionRow: View {
    let assertion: LedgerBalanceAssertion
    var showStatusIcon: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.ledgerFormat) private var format

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                if !typeSize.isAccessibilitySize {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        accountLabel.fixedSize()
                        Spacer(minLength: 4)
                        amountView.fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    accountLabel
                    amountView.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if assertion.tolerance != nil || !assertion.passed {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if !assertion.passed {
                        Text(mismatchText)
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(LedgerStyle.clay)
                    }
                    Spacer(minLength: 0)
                    if let tolerance = assertion.tolerance {
                        Text("± \(format.amount(.init(number: tolerance, currency: assertion.amount.currency), exact: true))")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(LedgerStyle.muted)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var mismatchText: String {
        guard let actual = assertion.actual else { return "Balance mismatch" }
        let code = assertion.amount.currency
        let diff = actual - assertion.amount.number
        return "Actual \(format.amount(.init(number: actual, currency: code))) (\(format.number(diff, currency: code, signed: true)))"
    }

    private var accountLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if showStatusIcon || !assertion.passed {
                Image(systemName: assertion.passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(assertion.passed ? LedgerStyle.positive : LedgerStyle.clay)
                    .accessibilityLabel(assertion.passed ? "Passed" : "Failed")
            }
            LedgerAccountPath(path: assertion.account)
                .font(.footnote.weight(.medium))
                .foregroundStyle(LedgerStyle.ink)
                .multilineTextAlignment(.leading)
        }
    }

    private var amountView: some View {
        LedgerAmountText(amount: assertion.amount, showCode: true, signed: false,
                         tint: assertion.passed ? LedgerStyle.ink : LedgerStyle.clay,
                         font: .subheadline.weight(.medium))
    }
}

#if canImport(UIKit)
/// Native UIKit-hosted row with UIContextMenuInteraction (previewProvider: nil) so
/// the row lifts in place and the live UIMenu is built once per press without mid-drag refreshes.
private struct RegisterContextMenuRow<Entry: View>: UIViewRepresentable {
    let targets: [String]
    let entry: Entry
    let onTap: () -> Void
    let onJump: ((String) -> Void)?
    let onDuplicate: (() -> Void)?
    @Environment(\.ledgerFormat) private var format

    func makeCoordinator() -> Coordinator {
        Coordinator(targets: targets, onTap: onTap, onJump: onJump, onDuplicate: onDuplicate)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIHostingConfiguration {
            entry.environment(\.ledgerFormat, format)
        }
        .margins(.all, 0)
        .makeContentView()
        view.backgroundColor = UIColor(LedgerStyle.background)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        view.addGestureRecognizer(tap)
        view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let contentView = uiView as? (UIView & UIContentView) {
            contentView.configuration = UIHostingConfiguration {
                entry.environment(\.ledgerFormat, format)
            }
            .margins(.all, 0)
        }
        context.coordinator.targets = targets
        context.coordinator.onTap = onTap
        context.coordinator.onJump = onJump
        context.coordinator.onDuplicate = onDuplicate
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0 else { return nil }
        let target = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let fitted = uiView.systemLayoutSizeFitting(
            target,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: width, height: fitted.height)
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var targets: [String]
        var onTap: () -> Void
        var onJump: ((String) -> Void)?
        var onDuplicate: (() -> Void)?

        init(targets: [String], onTap: @escaping () -> Void,
             onJump: ((String) -> Void)?, onDuplicate: (() -> Void)?) {
            self.targets = targets
            self.onTap = onTap
            self.onJump = onJump
            self.onDuplicate = onDuplicate
        }

        @objc func handleTap() {
            onTap()
        }

        private static func parentBreadcrumb(for path: String) -> String? {
            let parts = path.split(separator: ":")
            guard parts.count > 1 else { return nil }
            return parts.dropLast().map { LedgerAccountNames.short(String($0)) }.joined(separator: " › ")
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            let targets = self.targets
            let onJump = self.onJump
            let onDuplicate = self.onDuplicate
            var sections: [UIMenuElement] = []
            if let onDuplicate {
                let duplicateAction = UIAction(
                    title: "Duplicate",
                    image: UIImage(systemName: "plus.square.on.square")
                ) { _ in
                    onDuplicate()
                }
                sections.append(UIMenu(title: "", options: .displayInline, children: [duplicateAction]))
            }
            if let onJump, !targets.isEmpty {
                let actions = targets.map { target in
                    UIAction(
                        title: LedgerAccountNames.short(target),
                        subtitle: Self.parentBreadcrumb(for: target),
                        image: UIImage(systemName: "arrow.turn.down.right")
                    ) { _ in
                        onJump(target)
                    }
                }
                sections.append(UIMenu(title: "View in Account", options: .displayInline, children: actions))
            }
            guard !sections.isEmpty else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                UIMenu(title: "", children: sections)
            }
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            guard let view = interaction.view else { return nil }
            let params = UIPreviewParameters()
            params.backgroundColor = UIColor(LedgerStyle.background)
            params.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 12)
            return UITargetedPreview(view: view, parameters: params)
        }
    }
}
#endif

private struct JournalEntryView: View {
    var row: LedgerJournalRow
    var account: String?
    var focusedAccounts: Set<String>?
    var preferredCurrency: String?
    var useRowSummary: Bool
    var highlighted: Bool = false

    var body: some View {
        let tx = row.transaction
        let summary = LedgerTransactionSummary.make(for: tx, preferredCurrency: preferredCurrency)
        let hasBoth = !tx.payee.isEmpty && !tx.narration.isEmpty

        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if tx.flag == "!" {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(LedgerStyle.clay)
                            .accessibilityLabel("Pending")
                    }
                    Text(verbatim: hasBoth ? tx.payee : tx.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(tx.payee.isEmpty && tx.narration.isEmpty ? LedgerStyle.muted : LedgerStyle.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if useRowSummary {
                    if let scoped = row.summary {
                        LedgerAmountText(amount: scoped, showCode: true, signed: false,
                                         tint: scoped.number == 0 ? LedgerStyle.muted : LedgerStyle.ink,
                                         font: .subheadline.weight(.medium))
                            .fixedSize()
                    } else if let totals = row.scopedTotals {
                        let items = totals.amounts(preferred: preferredCurrency)
                        if items.isEmpty, let code = preferredCurrency {
                            LedgerAmountText(amount: .init(number: 0, currency: code), showCode: true, signed: false,
                                             tint: LedgerStyle.muted, font: .subheadline.weight(.medium))
                                .fixedSize()
                        } else if !items.isEmpty {
                            let preview = LedgerAmountPreview.make(from: items, maxLines: 3)
                            VStack(alignment: .trailing, spacing: 1) {
                                ForEach(preview.visible, id: \.currency) { amount in
                                    LedgerAmountText(amount: amount, showCode: true, signed: false,
                                                     tint: LedgerStyle.ink, font: .subheadline.weight(.medium))
                                        .fixedSize()
                                }
                                if preview.isTruncated {
                                    LedgerOverflowBadge(count: preview.hiddenCount)
                                        .padding(.top, 1)
                                }
                            }
                        }
                    }
                } else if let magnitude = summary.magnitude {
                    LedgerAmountText(amount: magnitude, showCode: true, signed: false,
                                     tint: LedgerStyle.ink, font: .subheadline.weight(.medium))
                        .fixedSize()
                }
            }

            if hasBoth || !tx.tags.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if hasBoth {
                        Text(verbatim: tx.narration)
                            .font(.footnote)
                            .foregroundStyle(LedgerStyle.muted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !tx.tags.isEmpty {
                        Text(verbatim: tx.tags.joined(separator: " "))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(LedgerStyle.accent)
                            .lineLimit(1)
                    }
                }
            }

            if !summary.legs.isEmpty {
                LedgerFlowLayout(spacing: 8, lineSpacing: 2) {
                    ForEach(summary.legs.indices, id: \.self) { index in
                        let leg = summary.legs[index]
                        let focused = focusedAccounts.map { $0.contains(leg.account) }
                            ?? account.map { LedgerDocument.contains(leg.account, in: $0) }
                            ?? false
                        LegToken(leg: leg, focused: focused)
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background {
            LedgerStyle.background
            if highlighted {
                LedgerStyle.accent.opacity(0.12)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct LegToken: View {
    let leg: LedgerTransactionSummary.Leg
    var focused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1.5) {
            Text(verbatim: leg.arrows)
                .font(.caption.weight(.semibold))
                .foregroundStyle(focused ? LedgerStyle.accent : LedgerStyle.faint)
            LedgerAccountPath(path: leg.account)
                .font(.caption.weight(focused ? .medium : .regular))
                .foregroundStyle(focused ? LedgerStyle.accent : LedgerStyle.muted)
                .multilineTextAlignment(.leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(accessibilityDirections) \(leg.account)")
    }

    private var accessibilityDirections: String {
        leg.directions.map {
            switch $0 {
            case .up: "debit"
            case .down: "credit"
            case .neutral: "entry"
            }
        }.joined(separator: " and ")
    }
}

private struct DetailPostingRow: View {
    let posting: LedgerPosting
    @Environment(\.dynamicTypeSize) private var typeSize

    private var direction: LedgerTransactionSummary.Leg.Direction {
        if let units = posting.units {
            if units.number > 0 { return .up }
            if units.number < 0 { return .down }
        }
        return .neutral
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            if let units = posting.units {
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            accountLabel.fixedSize()
                            Spacer(minLength: 0)
                            amount(units).fixedSize()
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        accountLabel
                        amount(units).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            } else {
                accountLabel.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !posting.annotation.isEmpty {
                Text(verbatim: posting.annotation)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(LedgerStyle.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var accountLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(verbatim: direction.arrow)
                .font(.caption.weight(.semibold))
                .foregroundStyle(LedgerStyle.faint)
            LedgerAccountPath(path: posting.account)
                .font(.footnote)
                .foregroundStyle(LedgerStyle.ink)
        }
    }

    private func amount(_ units: LedgerAmount) -> some View {
        LedgerAmountText(amount: units, showCode: true, signed: true,
                         tint: LedgerStyle.ink, font: .footnote.weight(.medium))
    }
}

struct TransactionSheet: View {
    let transaction: LedgerTransaction
    let document: LedgerDocument
    let sample: Bool
    var canWrite: Bool
    let save: (LedgerFiles.Change) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editing = false

    var body: some View {
        if editing, let source = transaction.source {
            TransactionForm(
                document: document,
                sample: sample,
                editing: transaction,
                source: source,
                onCancel: { editing = false },
                onSaved: { dismiss() },
                save: save
            )
        } else {
            NavigationStack {
                details
                    .foregroundStyle(LedgerStyle.ink)
                    .background(LedgerStyle.background.ignoresSafeArea())
                    .ledgerNavigationTitle("Transaction")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { dismiss() }
                        }
                        if transaction.source != nil {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Edit") { editing = true }
                                    .fontWeight(.semibold)
                                    .disabled(!canWrite)
                            }
                        }
                    }
            }
            .tint(LedgerStyle.accent)
        }
    }

    private var details: some View {
        let hasBoth = !transaction.payee.isEmpty && !transaction.narration.isEmpty
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(transaction.date.formatted(.dateTime.year().month(.abbreviated).day()))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(LedgerStyle.muted)
                        if transaction.flag == "!" {
                            Label("Pending", systemImage: "exclamationmark.circle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(LedgerStyle.clay)
                        }
                    }
                    Text(verbatim: hasBoth ? transaction.payee : transaction.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(LedgerStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if hasBoth {
                        Text(verbatim: transaction.narration)
                            .font(.subheadline)
                            .foregroundStyle(LedgerStyle.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !transaction.tags.isEmpty {
                        LedgerFlowLayout(spacing: 6, lineSpacing: 4) {
                            ForEach(transaction.tags, id: \.self) { tag in
                                Text(verbatim: tag)
                                    .font(.system(.caption2, design: .monospaced).weight(.medium))
                                    .foregroundStyle(LedgerStyle.accent)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(LedgerStyle.accentTint, in: Capsule())
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("POSTINGS")
                        .font(.caption2.weight(.semibold))
                        .tracking(0.6)
                        .foregroundStyle(LedgerStyle.muted)
                        .padding(.leading, 2)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(transaction.postings.indices, id: \.self) { index in
                            if index > 0 { LedgerRule().padding(.horizontal, 12) }
                            DetailPostingRow(posting: transaction.postings[index])
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                        }
                    }
                    .ledgerPanel(radius: 10)
                }

                if let source = transaction.source {
                    Text(verbatim: "\(source.path):\(source.line)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(LedgerStyle.faint)
                        .textSelection(.enabled)
                        .padding(.leading, 2)
                }
            }
            .padding(LedgerStyle.margin)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
    }
}

struct JournalJumpDateSheet: View {
    private let dates: [Date]
    private let entryCounts: [Date: Int]
    private let oldest: Date
    private let newest: Date
    private let todayStart: Date
    private let onJump: (Date) -> Void
    @State private var selected: Date
    @Environment(\.dismiss) private var dismiss

    init(days: [LedgerJournalDay], initialDate: Date?, today: Date, onJump: @escaping (Date) -> Void) {
        let extracted = days.map(\.date)
        var counts: [Date: Int] = [:]
        counts.reserveCapacity(days.count)
        for day in days {
            counts[day.date] = day.rows.count + day.assertions.count
        }
        let todayStart = LedgerDates.calendar.startOfDay(for: today)
        let oldest = extracted.min() ?? todayStart
        let newest = extracted.max() ?? todayStart
        let candidate = initialDate.map { LedgerDates.calendar.startOfDay(for: $0) } ?? newest
        let clamped = min(max(candidate, oldest), newest)

        self.dates = extracted
        self.entryCounts = counts
        self.oldest = oldest
        self.newest = newest
        self.todayStart = todayStart
        self.onJump = onJump
        _selected = State(initialValue: clamped)
    }

    private var dateRange: ClosedRange<Date> { oldest...newest }

    private var selectedDay: Date {
        LedgerDates.calendar.startOfDay(for: selected)
    }

    private var resolvedTarget: Date? {
        LedgerJournalAnchor.target(for: selectedDay, in: dates)
    }

    var body: some View {
        let selectedDay = selectedDay
        let target = resolvedTarget
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if oldest != newest {
                        HStack(spacing: 8) {
                            quickJumpButton("Latest", date: newest)
                            if dateRange.contains(todayStart), todayStart != newest, todayStart != oldest {
                                quickJumpButton("Today", date: todayStart)
                            }
                            quickJumpButton("Oldest", date: oldest)
                            Spacer(minLength: 0)
                        }
                    }

                    DatePicker("Date", selection: $selected, in: dateRange, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .environment(\.calendar, LedgerDates.calendar)
                        .environment(\.timeZone, LedgerDates.calendar.timeZone)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .ledgerPanel(radius: 12)

                    if let target {
                        Text(statusMessage(selectedDay: selectedDay, target: target))
                            .font(.footnote)
                            .foregroundStyle(entryCounts[selectedDay] != nil ? LedgerStyle.muted : LedgerStyle.accent)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle("Jump to Date")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Jump") {
                        onJump(selectedDay)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(target == nil)
                    .accessibilityLabel(target.map { "Jump to \($0.ledgerDayLabel)" } ?? "Jump")
                }
            }
        }
        .tint(LedgerStyle.accent)
        .presentationDetents([.height(540), .large])
    }

    private func statusMessage(selectedDay: Date, target: Date) -> String {
        if let count = entryCounts[selectedDay] {
            return "\(count) \(count == 1 ? "entry" : "entries") on \(selectedDay.ledgerDayLabel)"
        }
        return "No entries on \(selectedDay.ledgerDayLabel). Jumps to \(target.ledgerDayLabel)."
    }

    private func quickJumpButton(_ title: String, date: Date) -> some View {
        let active = selectedDay == date
        return Button {
            selected = date
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(active ? LedgerStyle.accent : LedgerStyle.ink)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(active ? LedgerStyle.accentTint : LedgerStyle.surface, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(active ? LedgerStyle.accent.opacity(0.4) : LedgerStyle.line, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )
                .contentShape(Rectangle().inset(by: -4))
        }
        .buttonStyle(LedgerPress())
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityHint("Selects \(date.ledgerDayLabel).")
    }
}

extension View {
    func ledgerNavigationTitle(_ title: String) -> some View {
        #if os(iOS)
        navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        #else
        navigationTitle(title)
        #endif
    }

    func ledgerCodeInput() -> some View {
        #if os(iOS)
        autocorrectionDisabled().textInputAutocapitalization(.never)
        #else
        autocorrectionDisabled()
        #endif
    }
}
