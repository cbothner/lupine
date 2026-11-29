import SwiftUI

/// Journal and account activity use the same compact double-entry register.
struct LedgerRegister: View {
    var days: [LedgerJournalDay]
    var today: Date
    var account: String? = nil
    var preferredCurrency: String? = nil
    var canWrite: Bool
    var open: (LedgerTransaction) -> Void

    var body: some View {
        if days.isEmpty {
            Text(account == nil ? "No transactions in this period." : "No activity for this account in this period.")
                .font(.footnote)
                .foregroundStyle(LedgerStyle.muted)
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 20)
        }
        ForEach(days) { day in
            VStack(alignment: .leading, spacing: 0) {
                dateHeading(day.date)
                ForEach(day.rows) { row in
                    Button { open(row.transaction) } label: {
                        JournalEntryView(row: row, account: account, preferredCurrency: preferredCurrency)
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityHint(canWrite && row.transaction.source != nil ? "Opens transaction details, where you can edit it." : "Opens transaction details.")
                    .accessibilityInputLabels(["Open \(row.transaction.headline)"])
                    .accessibilityAction(named: Text("Open transaction")) { open(row.transaction) }
                    if row.id != day.rows.last?.id {
                        LedgerRule(opacity: 0.7).padding(.leading, LedgerStyle.margin)
                    }
                }
            }
            .id(day.date)
        }
    }

    private func dateHeading(_ date: Date) -> some View {
        let dateStyle = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let showYear = !LedgerDates.calendar.isDate(date, equalTo: today, toGranularity: .year)
        return VStack(spacing: 0) {
            LedgerRule()
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(date.formatted(showYear ? dateStyle.year() : dateStyle))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LedgerStyle.ink)
                Text(date.formatted(.dateTime.weekday(.abbreviated)))
                    .font(.caption)
                    .foregroundStyle(LedgerStyle.faint)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.vertical, 5)
            .background(LedgerStyle.surface)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(date.formatted(.dateTime.weekday(.wide).year().month(.wide).day()))
            .accessibilityAddTraits(.isHeader)
            LedgerRule()
        }
    }
}

private struct JournalEntryView: View {
    var row: LedgerJournalRow
    var account: String?
    var preferredCurrency: String?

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
                if let magnitude = summary.magnitude {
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
                        let focused = account.map { LedgerDocument.contains(leg.account, in: $0) } ?? false
                        LegToken(leg: leg, focused: focused)
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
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
    var canWrite: Bool
    let save: (LedgerFiles.Change) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var raw = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Group {
                if editing { editor }
                else { details }
            }
            .foregroundStyle(LedgerStyle.ink)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle(editing ? "Edit Source" : "Transaction")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing ? "Cancel" : "Done") {
                        if editing { editing = false; error = nil } else { dismiss() }
                    }
                    .disabled(saving)
                }
                if let source = transaction.source {
                    ToolbarItem(placement: .confirmationAction) {
                        if saving { ProgressView() }
                        else if editing { Button("Save") { submit(source) }.fontWeight(.semibold).disabled(raw == source.text || !canWrite) }
                        else {
                            Button("Edit") { raw = source.text; editing = true }.fontWeight(.semibold).disabled(!canWrite)
                        }
                    }
                }
            }
        }
        .tint(LedgerStyle.accent)
        .interactiveDismissDisabled(saving)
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

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let source = transaction.source {
                Text(verbatim: "\(source.path):\(source.line)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(LedgerStyle.muted)
            }
            TextEditor(text: $raw)
                .font(.system(.footnote, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .ledgerPanel(radius: 10)
                .ledgerCodeInput()
                .accessibilityLabel("Beancount transaction source")
                .disabled(saving)
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(LedgerStyle.clay)
            }
        }
        .padding(LedgerStyle.margin)
    }

    private func submit(_ source: LedgerSource) {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await save(.replace(source: source, text: raw))
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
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
