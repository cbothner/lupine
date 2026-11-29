import SwiftUI

struct JournalDayView: View {
    var day: LedgerJournalDay
    var showYear: Bool
    var filter: String?
    var open: (LedgerTransaction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                let dateStyle = Date.FormatStyle.dateTime.month(.abbreviated).day()
                Text(day.date.formatted(showYear ? dateStyle.year() : dateStyle))
                    .font(.caption.weight(.semibold)).foregroundStyle(LedgerStyle.ink)
                Text(day.date.formatted(.dateTime.weekday(.abbreviated)))
                    .font(.caption).foregroundStyle(LedgerStyle.faint)
            }
            .padding(.leading, 3)
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(day.rows) { row in
                    if row.id != day.rows.first?.id {
                        Rectangle().fill(LedgerStyle.line).frame(height: 1).padding(.leading, 13)
                    }
                    Button { open(row.transaction) } label: {
                        JournalEntryView(row: row, filter: filter)
                    }
                    .buttonStyle(LedgerPress())
                }
            }
            .ledgerPanel(radius: 15)
        }
    }
}

private struct JournalEntryView: View {
    var row: LedgerJournalRow
    var filter: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if row.transaction.flag == "!" {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption2).foregroundStyle(LedgerStyle.clay)
                        .accessibilityLabel("Pending")
                }
                Text(verbatim: row.transaction.headline)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(LedgerStyle.ink)
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                Spacer(minLength: 2)
                if let summary = row.summary {
                    LedgerAmountText(amount: summary, signed: true, tint: LedgerStyle.muted, quiet: true)
                        .accessibilityHint("Filtered account subtotal")
                }
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(LedgerStyle.faint)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 3) {
                ForEach(row.transaction.postings.indices, id: \.self) { index in
                    let posting = row.transaction.postings[index]
                    PostingLine(posting: posting, focused: filter.map { LedgerDocument.contains(posting.account, in: $0) } ?? false)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct PostingLine: View {
    let posting: LedgerPosting
    var focused = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: posting.account.replacingOccurrences(of: ":", with: ":\u{200B}"))
                .font(.caption.weight(focused ? .semibold : .regular))
                .foregroundStyle(focused ? LedgerStyle.accent : LedgerStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(posting.account)
            Spacer(minLength: 0)
            if let amount = posting.units {
                LedgerAmountText(amount: amount, signed: true, quiet: true, column: true)
                    .frame(maxWidth: 152, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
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
