import SwiftUI

/// Journal and account activity use the same unabridged register.
struct LedgerRegister: View {
    var days: [LedgerJournalDay]
    var today: Date
    var account: String? = nil
    var canWrite: Bool
    var open: (LedgerTransaction) -> Void

    var body: some View {
        if days.isEmpty {
            Text(account == nil ? "No transactions in this period." : "No activity for this account in this period.")
                .font(.subheadline).foregroundStyle(LedgerStyle.muted)
                .padding(.vertical, 18)
        }
        ForEach(days) { day in
            VStack(alignment: .leading, spacing: 0) {
                dateHeading(day.date)
                ForEach(day.rows) { row in
                    Button { open(row.transaction) } label: {
                        JournalEntryView(row: row, account: account)
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityHint(canWrite && row.transaction.source != nil ? "Opens transaction details, where you can edit it." : "Opens transaction details.")
                    .accessibilityInputLabels(["Open \(row.transaction.headline)"])
                    .accessibilityAction(named: Text("Open transaction")) { open(row.transaction) }
                    if row.id != day.rows.last?.id { LedgerRule() }
                }
            }
            .padding(.top, 2)
            .id(day.date)
        }
    }

    private func dateHeading(_ date: Date) -> some View {
        let dateStyle = Date.FormatStyle.dateTime.month(.abbreviated).day()
        let showYear = !LedgerDates.calendar.isDate(date, equalTo: today, toGranularity: .year)
        return VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(date.formatted(showYear ? dateStyle.year() : dateStyle)).fontWeight(.semibold).fixedSize()
                    Text(date.formatted(.dateTime.weekday(.abbreviated))).foregroundStyle(LedgerStyle.muted).fixedSize()
                }
                Text(date.formatted(showYear ? dateStyle.year() : dateStyle)).fontWeight(.semibold)
            }
            .font(.caption)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(date.formatted(.dateTime.weekday(.wide).year().month(.wide).day()))
            .accessibilityAddTraits(.isHeader)
            LedgerRule().accessibilityHidden(true)
        }
        .padding(.top, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct JournalEntryView: View {
    var row: LedgerJournalRow
    var account: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if row.transaction.flag == "!" {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption).foregroundStyle(LedgerStyle.clay)
                        .accessibilityLabel("Pending")
                }
                Text(verbatim: row.transaction.headline)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(LedgerStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(LedgerStyle.faint)
                    .accessibilityHidden(true)
            }
            ForEach(row.transaction.postings.indices, id: \.self) { index in
                let posting = row.transaction.postings[index]
                PostingLine(posting: posting, focused: account.map { LedgerDocument.contains(posting.account, in: $0) } ?? false)
            }
            if let summary = row.summary {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        subtotalLabel.fixedSize()
                        Spacer(minLength: 0)
                        subtotal(summary).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        subtotalLabel
                        subtotal(summary).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
        .padding(.vertical, 9)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var subtotalLabel: some View {
        Text("Account subtotal").font(.caption).foregroundStyle(LedgerStyle.muted)
    }

    private func subtotal(_ amount: LedgerAmount) -> some View {
        LedgerAmountText(amount: amount, signed: true, tint: LedgerStyle.muted, quiet: true, column: true)
    }
}

private struct PostingLine: View {
    let posting: LedgerPosting
    var focused = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let units = posting.units {
            ViewThatFits(in: .horizontal) {
                if !typeSize.isAccessibilitySize {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        path.fixedSize()
                        Spacer(minLength: 0)
                        amount(units).fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    path
                    amount(units).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .accessibilityElement(children: .combine)
        } else {
            path.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var path: some View {
        LedgerAccountPath(path: posting.account)
            .font(.caption.weight(focused ? .semibold : .regular))
            .foregroundStyle(focused ? LedgerStyle.accent : LedgerStyle.muted)
    }

    private func amount(_ units: LedgerAmount) -> some View {
        LedgerAmountText(amount: units, signed: true, tint: focused ? LedgerStyle.accent : LedgerStyle.ink, quiet: true, column: true)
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
            .ledgerNavigationTitle(editing ? "Edit Transaction" : "Transaction")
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
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(transaction.date.formatted(.dateTime.year().month(.abbreviated).day()))
                        if transaction.flag == "!" { Label("Pending", systemImage: "exclamationmark.circle") }
                    }
                    .font(.footnote.weight(.medium)).foregroundStyle(LedgerStyle.muted)
                    Text(verbatim: transaction.headline).font(.system(.title, design: .serif).weight(.medium))
                    if !transaction.tags.isEmpty {
                        Text(transaction.tags.joined(separator: "  ")).font(.caption.monospaced()).foregroundStyle(LedgerStyle.accent)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(transaction.postings.indices, id: \.self) { index in
                        if index > 0 { Divider().overlay(LedgerStyle.line).padding(.horizontal, 12) }
                        let posting = transaction.postings[index]
                        VStack(alignment: .trailing, spacing: 4) {
                            PostingLine(posting: posting)
                            if !posting.annotation.isEmpty {
                                Text(posting.annotation).font(.caption.monospaced()).foregroundStyle(LedgerStyle.muted)
                            }
                        }
                        .padding(12)
                    }
                }
                .ledgerPanel()
                if let source = transaction.source {
                    Text("\(source.path):\(source.line)").font(.caption.monospaced()).foregroundStyle(LedgerStyle.faint)
                        .textSelection(.enabled)
                }
            }
            .padding(LedgerStyle.margin).frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let source = transaction.source {
                Text("\(source.path):\(source.line)").font(.caption.monospaced()).foregroundStyle(LedgerStyle.muted)
            }
            TextEditor(text: $raw)
                .font(.system(.footnote, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .ledgerPanel(radius: 12)
                .ledgerCodeInput()
                .accessibilityLabel("Beancount transaction source")
                .disabled(saving)
            if let error { Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(LedgerStyle.clay) }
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
