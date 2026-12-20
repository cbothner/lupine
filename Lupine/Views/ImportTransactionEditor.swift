import SwiftUI
import Foundation

/// Fast 2-tap account picker launched when tapping a posting account (especially `Expenses:FIXME`)
/// directly on an Import Review card.
struct QuickAccountPickerSheet: View {
    private struct AccountEntry {
        let name: String
        let folded: String
        let leaf: String
        let isBalanceSheet: Bool
    }

    let document: LedgerDocument
    let date: Date
    let currentAccount: String
    let transactionTitle: String
    var navigationTitle: String = "Choose Account"
    var prioritizeBalanceSheet: Bool = false
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    private let orderedEntries: [AccountEntry]

    init(
        document: LedgerDocument,
        date: Date,
        currentAccount: String,
        transactionTitle: String,
        navigationTitle: String = "Choose Account",
        prioritizeBalanceSheet: Bool = false,
        onSelect: @escaping (String) -> Void
    ) {
        self.document = document
        self.date = date
        self.currentAccount = currentAccount
        self.transactionTitle = transactionTitle
        self.navigationTitle = navigationTitle
        self.prioritizeBalanceSheet = prioritizeBalanceSheet
        self.onSelect = onSelect

        let day = LedgerDates.calendar.startOfDay(for: date)
        var openSet: Set<String> = []
        openSet.reserveCapacity(document.accounts.count)
        for account in document.accounts.values where account.opened != nil && account.isOpen(on: day) {
            openSet.insert(account.name)
        }
        var recent: [String] = []
        var seen: Set<String> = []
        for tx in document.transactions.reversed() {
            for p in tx.postings where openSet.contains(p.account) && seen.insert(p.account).inserted {
                recent.append(p.account)
            }
            if recent.count >= 60 { break }
        }
        let remaining = openSet.subtracting(seen).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        let ordered = recent + remaining
        let finalNames: [String]
        if prioritizeBalanceSheet {
            let primary = ordered.filter { $0.hasPrefix("Liabilities:") || $0.hasPrefix("Assets:") }
            let secondary = ordered.filter { !$0.hasPrefix("Liabilities:") && !$0.hasPrefix("Assets:") }
            finalNames = primary + secondary
        } else {
            finalNames = ordered
        }
        self.orderedEntries = finalNames.map { name in
            AccountEntry(
                name: name,
                folded: name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current),
                leaf: LedgerAccountNames.short(name)
                    .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current),
                isBalanceSheet: name.hasPrefix("Liabilities:") || name.hasPrefix("Assets:")
            )
        }
    }

    private func filteredAccounts() -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return orderedEntries.map(\.name)
        }

        let needle = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        let words = needle.split { $0.isWhitespace || $0 == ":" }
        var scored: [(rank: Int, entry: AccountEntry)] = []
        for entry in orderedEntries {
            if entry.leaf == needle || entry.folded == needle {
                scored.append((0, entry))
            } else if entry.leaf.hasPrefix(needle) {
                scored.append((1, entry))
            } else if entry.folded.hasPrefix(needle) {
                scored.append((2, entry))
            } else if words.allSatisfy({ entry.folded.contains($0) }) {
                scored.append((3, entry))
            }
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                if prioritizeBalanceSheet && lhs.entry.isBalanceSheet != rhs.entry.isBalanceSheet {
                    return lhs.entry.isBalanceSheet
                }
                return lhs.entry.name.localizedStandardCompare(rhs.entry.name) == .orderedAscending
            }
            .map(\.entry.name)
    }

    private func customValidAccount(given results: [String]) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Beancount.validAccount(trimmed), !results.contains(trimmed) else { return nil }
        return trimmed
    }

    var body: some View {
        let results = filteredAccounts()
        let custom = customValidAccount(given: results)
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: transactionTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(LedgerStyle.muted)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.footnote)
                            .foregroundStyle(LedgerStyle.faint)
                        TextField("Search accounts (e.g. Groceries, Rent)", text: $query)
                            .font(.subheadline)
                            .focused($searchFocused)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .submitLabel(.done)
                            .onSubmit {
                                if let first = results.first {
                                    choose(first)
                                } else if let custom {
                                    choose(custom)
                                }
                            }
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(LedgerStyle.faint)
                            }
                            .buttonStyle(LedgerPress())
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(LedgerStyle.surface, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(LedgerStyle.line, lineWidth: 0.5))
                }
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 10)

                LedgerRule()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let custom {
                            Button { choose(custom) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.footnote)
                                        .foregroundStyle(LedgerStyle.accent)
                                    LedgerAccountPath(path: custom)
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(LedgerStyle.accent)
                                    Spacer(minLength: 4)
                                    Text("Use account")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(LedgerStyle.muted)
                                }
                                .padding(.horizontal, LedgerStyle.margin)
                                .frame(minHeight: 42)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(LedgerPress())
                            LedgerRule(opacity: 0.6).padding(.leading, LedgerStyle.margin)
                        }

                        if results.isEmpty {
                            Text("No matching open accounts for \(LedgerDates.iso(date)).")
                                .font(.footnote)
                                .foregroundStyle(LedgerStyle.muted)
                                .padding(LedgerStyle.margin)
                        } else {
                            let lastAccount = results.last
                            ForEach(results, id: \.self) { name in
                                Button { choose(name) } label: {
                                    HStack(spacing: 8) {
                                        LedgerAccountPath(path: name)
                                            .font(.footnote.weight(name == currentAccount ? .semibold : .regular))
                                            .foregroundStyle(name == currentAccount ? LedgerStyle.accent : LedgerStyle.ink)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 4)
                                        if name == currentAccount {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(LedgerStyle.accent)
                                        }
                                    }
                                    .padding(.horizontal, LedgerStyle.margin)
                                    .frame(minHeight: 42)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(LedgerPress())
                                if name != lastAccount {
                                    LedgerRule(opacity: 0.5).padding(.leading, LedgerStyle.margin)
                                }
                            }
                        }
                    }
                }
            }
            .background(LedgerStyle.background.ignoresSafeArea())
            .foregroundStyle(LedgerStyle.ink)
            .ledgerNavigationTitle(navigationTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task {
                try? await Task.sleep(for: .milliseconds(250))
                searchFocused = true
            }
        }
        .tint(LedgerStyle.accent)
    }

    private func choose(_ account: String) {
        onSelect(account)
        dismiss()
    }
}

/// Full Fava-style editor for an imported transaction or directive before committing to the ledger.
struct ImportTransactionEditor: View {
    private enum Field: Hashable {
        case payee, memo, tag, account(UUID), amount(UUID), annotation(UUID), directive
    }

    let document: LedgerDocument
    let onSave: (ImportDraftItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.ledgerFormat) private var format
    @FocusState private var focus: Field?

    @State private var draft: ImportDraftItem
    @State private var accountQueries: [UUID: String] = [:]
    @State private var expandedAnnotations: Set<UUID>
    @State private var tagInput = ""
    @State private var showingTags: Bool
    @State private var currencyPickerPostingID: UUID?
    @State private var currencyQuery = ""

    private let suggestions: LedgerEntrySuggestions
    private let defaultCurrency: String

    init(item: ImportDraftItem, document: LedgerDocument, onSave: @escaping (ImportDraftItem) -> Void) {
        self.document = document
        self.onSave = onSave
        self.suggestions = LedgerEntrySuggestions(document: document)
        self.defaultCurrency = document.operatingCurrencies.first ?? "CAD"
        _draft = State(initialValue: item)
        _expandedAnnotations = State(initialValue: Set(item.postings.filter { !$0.annotation.isEmpty }.map(\.id)))
        _showingTags = State(initialValue: !item.tags.isEmpty)
    }

    private var decimalSeparator: String { Locale.current.decimalSeparator ?? "." }

    private var pendingTagValid: Bool {
        tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || LedgerDraft.normalizeTag(tagInput) != nil
    }

    var body: some View {
        let status = draft.validationStatus(in: document, decimalSeparator: decimalSeparator)
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if case .transaction = draft.kind {
                            headerPanel
                            postingsPanel(status: status)
                            if !draft.metaDisplay.isEmpty {
                                metadataPanel
                            }
                        } else {
                            directiveEditorPanel(status: status)
                        }
                    }
                    .padding(LedgerStyle.margin)
                    .frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: focus) { old, next in
                    if old == .tag && next != .tag {
                        commitTagInput()
                    }
                    if case .account(let id) = next,
                       let idx = draft.postings.firstIndex(where: { $0.id == id }),
                       draft.postings[idx].account.uppercased().contains(":FIXME") {
                        draft.postings[idx].account = ""
                        accountQueries[id] = ""
                    }
                    if let next, next != .payee {
                        withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo(next, anchor: .top) }
                    }
                }
            }
            .background(LedgerStyle.background.ignoresSafeArea())
            .foregroundStyle(LedgerStyle.ink)
            .ledgerNavigationTitle("Edit Imported Entry")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commitTagInput()
                        var updated = draft
                        updated.isEdited = true
                        updated.isAccepted = true
                        onSave(updated)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!status.canImport || !pendingTagValid)
                }
            }
        }
        .tint(LedgerStyle.accent)
    }

    private var headerPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    fieldLabel("Date")
                    Spacer(minLength: 0)
                    DatePicker("Date", selection: $draft.date, displayedComponents: .date)
                        .labelsHidden()
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)

                LedgerRule().padding(.leading, 12)

                HStack(spacing: 10) {
                    fieldLabel("Flag")
                    Spacer(minLength: 0)
                    Picker("Flag", selection: $draft.flag) {
                        Text("Cleared (*)").tag("*")
                        Text("Pending (!)").tag("!")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 210)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)

                LedgerRule().padding(.leading, 12)

                HStack(spacing: 10) {
                    fieldLabel("Payee")
                    TextField("Optional", text: $draft.payee)
                        .font(.subheadline)
                        .focused($focus, equals: .payee)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { focus = .memo }
                    if !draft.payee.isEmpty {
                        Button {
                            draft.payee = ""
                            focus = .payee
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(LedgerStyle.faint)
                                .frame(width: 28, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(LedgerPress())
                        .accessibilityLabel("Clear payee")
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)

                if focus == .payee {
                    let matches = suggestions.payeeMatches(draft.payee).filter { $0 != draft.payee }
                    suggestionList(matches, title: draft.payee.isEmpty ? "Recent payees" : "Matching payees") { name in
                        draft.payee = name
                        focus = .memo
                    }
                }

                LedgerRule().padding(.leading, 12)

                HStack(spacing: 10) {
                    fieldLabel("Memo")
                    TextField("Narration", text: $draft.narration)
                        .font(.subheadline)
                        .focused($focus, equals: .memo)
                        .submitLabel(.next)
                        .onSubmit {
                            if let firstID = draft.postings.first?.id { focus = .account(firstID) }
                        }
                    if !draft.narration.isEmpty {
                        Button { draft.narration = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(LedgerStyle.faint)
                        }
                        .buttonStyle(LedgerPress())
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .id(Field.memo)

                if showingTags || !draft.tags.isEmpty {
                    LedgerRule().padding(.leading, 12)
                    tagsRow
                }
            }
            .ledgerPanel(radius: 10)

            if !showingTags && draft.tags.isEmpty {
                Button {
                    showingTags = true
                    focus = .tag
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "number").font(.caption2.weight(.semibold))
                        Text("Add tag").font(.caption.weight(.medium))
                    }
                    .foregroundStyle(LedgerStyle.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .buttonStyle(LedgerPress())
            }
        }
    }

    private var tagsRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                fieldLabel("Tags").padding(.top, 10)
                VStack(alignment: .leading, spacing: 6) {
                    if !draft.tags.isEmpty {
                        LedgerFlowLayout(spacing: 6, lineSpacing: 5) {
                            ForEach(draft.tags, id: \.self) { tag in
                                Button {
                                    draft.tags.removeAll { $0 == tag }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(verbatim: tag).font(.system(.caption, design: .monospaced).weight(.medium))
                                        Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
                                    }
                                    .foregroundStyle(LedgerStyle.accent)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(LedgerStyle.accentTint, in: Capsule())
                                }
                                .buttonStyle(LedgerPress())
                            }
                        }
                        .padding(.top, 8)
                    }
                    HStack(spacing: 6) {
                        TextField("#tag", text: $tagInput)
                            .font(.system(.footnote, design: .monospaced))
                            .focused($focus, equals: .tag)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .submitLabel(.done)
                            .onSubmit {
                                commitTagInput()
                                focus = nil
                            }
                        if let normalized = LedgerDraft.normalizeTag(tagInput), !draft.tags.contains(normalized) {
                            Button("Add") { commitTagInput() }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(LedgerStyle.accent)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .frame(minHeight: 36)
                }
            }
            .padding(.horizontal, 12)
            .id(Field.tag)

            if focus == .tag {
                let matches = suggestions.tagMatches(tagInput).filter { !draft.tags.contains($0) }
                suggestionList(matches, title: tagInput.isEmpty ? "Recent tags" : "Matching tags") { tag in
                    if let normalized = LedgerDraft.normalizeTag(tag), !draft.tags.contains(normalized) {
                        draft.tags.append(normalized)
                    }
                    tagInput = ""
                    focus = nil
                }
            }
        }
    }

    private func postingsPanel(status: ImportDraftItem.ValidationStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("POSTINGS")
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(LedgerStyle.muted)
                Spacer(minLength: 4)
                statusBadge(status)
            }
            .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach($draft.postings) { $posting in
                    if posting.id != draft.postings.first?.id { LedgerRule() }
                    postingEditorRow($posting)
                }
                LedgerRule()
                Button {
                    let next = ImportDraftPosting(currency: draft.postings.last?.currency ?? defaultCurrency)
                    draft.postings.append(next)
                    focus = .account(next.id)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus").font(.caption.weight(.semibold))
                        Text("Add posting").font(.footnote.weight(.medium))
                    }
                    .foregroundStyle(LedgerStyle.accent)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
            }
            .ledgerPanel(radius: 10)
        }
    }

    private func postingEditorRow(_ posting: Binding<ImportDraftPosting>) -> some View {
        let id = posting.wrappedValue.id
        let acct = posting.wrappedValue.account
        let needsReview = ImportDraftItem.postingNeedsReview(acct, on: draft.date, in: document)
        let negative = posting.wrappedValue.negative

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(verbatim: posting.wrappedValue.isAutoAmount ? "≈" : (negative ? "↓" : "↑"))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(posting.wrappedValue.isAutoAmount ? LedgerStyle.muted : (negative ? LedgerStyle.clay : LedgerStyle.positive))
                    .frame(width: 14, alignment: .center)

                TextField("Account", text: accountBinding(posting))
                    .font(.footnote.weight(needsReview ? .regular : .medium))
                    .foregroundStyle(needsReview ? LedgerStyle.clay : LedgerStyle.ink)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused($focus, equals: .account(id))
                    .submitLabel(.next)
                    .onSubmit {
                        let query = accountQueries[id] ?? acct
                        if let match = suggestions.accountMatches(query, on: draft.date).first,
                           !ImportDraftItem.isAccountOpenOrAutoOpened(acct, on: draft.date, in: document) {
                            posting.account.wrappedValue = match
                            accountQueries[id] = nil
                        }
                        focus = .amount(id)
                    }

                if focus == .account(id), !acct.isEmpty || !(accountQueries[id] ?? "").isEmpty {
                    Button {
                        posting.account.wrappedValue = ""
                        accountQueries[id] = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(LedgerStyle.faint)
                            .frame(width: 28, height: 34)
                    }
                    .buttonStyle(LedgerPress())
                }

                Menu {
                    if expandedAnnotations.contains(id) {
                        Button("Remove Price or Cost", role: .destructive) {
                            expandedAnnotations.remove(id)
                            posting.annotation.wrappedValue = ""
                        }
                    } else {
                        Button("Add Price or Cost…") {
                            expandedAnnotations.insert(id)
                            focus = .annotation(id)
                        }
                    }
                    if !posting.wrappedValue.isAutoAmount {
                        Button("Leave Amount Auto-Balanced") {
                            posting.quantity.wrappedValue = ""
                            posting.annotation.wrappedValue = ""
                            expandedAnnotations.remove(id)
                        }
                    }
                    if draft.postings.count > 2 {
                        Button("Remove Posting", role: .destructive) {
                            draft.postings.removeAll { $0.id == id }
                            accountQueries[id] = nil
                            expandedAnnotations.remove(id)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LedgerStyle.faint)
                        .frame(width: 28, height: 34)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .frame(minHeight: 36)
            .id(Field.account(id))

            if focus == .account(id) {
                let query = accountQueries[id] ?? acct
                let matches = suggestions.accountMatches(query, on: draft.date).filter { $0 != acct }
                if !matches.isEmpty {
                    suggestionList(matches, title: query.isEmpty ? "Suggested accounts" : "Matching accounts") { chosen in
                        posting.account.wrappedValue = chosen
                        accountQueries[id] = nil
                        focus = .amount(id)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    posting.negative.wrappedValue.toggle()
                } label: {
                    Text(verbatim: negative ? "−" : "+")
                        .font(.subheadline.weight(.semibold).monospaced())
                        .foregroundStyle(negative ? LedgerStyle.clay : LedgerStyle.positive)
                        .frame(width: 30, height: 26)
                        .background(negative ? LedgerStyle.peach : LedgerStyle.mint, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(LedgerPress())

                TextField("Auto-balance", text: posting.quantity)
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .focused($focus, equals: .amount(id))
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .onChange(of: posting.quantity.wrappedValue) { _, new in
                        if let sign = new.first, ["-", "−", "+"].contains(sign) {
                            posting.negative.wrappedValue = sign != "+"
                            posting.quantity.wrappedValue = String(new.dropFirst())
                        }
                    }

                Button {
                    if currencyPickerPostingID == id {
                        currencyPickerPostingID = nil
                    } else {
                        currencyQuery = ""
                        currencyPickerPostingID = id
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(verbatim: posting.wrappedValue.currency)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(LedgerStyle.faint)
                    }
                    .foregroundStyle(LedgerStyle.ink)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(LedgerPress())
            }
            .padding(.leading, 30)
            .padding(.trailing, 12)
            .padding(.bottom, expandedAnnotations.contains(id) || currencyPickerPostingID == id ? 6 : 9)
            .padding(.top, 2)
            .id(Field.amount(id))

            if currencyPickerPostingID == id {
                currencyPickerRow(for: posting)
            }

            if expandedAnnotations.contains(id) {
                TextField("@ price or {cost}", text: posting.annotation)
                    .font(.system(.caption, design: .monospaced))
                    .focused($focus, equals: .annotation(id))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(.leading, 30)
                    .padding(.trailing, 12)
                    .padding(.bottom, 9)
                    .frame(minHeight: 30)
                    .id(Field.annotation(id))
            }
        }
    }

    private func currencyPickerRow(for posting: Binding<ImportDraftPosting>) -> some View {
        let choices = suggestions.currencyChoices(
            for: posting.wrappedValue.account,
            preferred: defaultCurrency,
            extra: [posting.wrappedValue.currency]
        )
        let matches = LedgerEntrySuggestions.currencyMatches(currencyQuery, in: choices)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Currency (e.g. CAD, USD)", text: $currencyQuery)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.characters)
                    #endif
                    .submitLabel(.done)
                    .onSubmit {
                        if let first = matches.first {
                            posting.currency.wrappedValue = first
                        } else if let custom = LedgerEntrySuggestions.normalizeCurrency(currencyQuery) {
                            posting.currency.wrappedValue = custom
                        }
                        currencyPickerPostingID = nil
                    }
                Button("Close") { currencyPickerPostingID = nil }
                    .font(.caption)
                    .foregroundStyle(LedgerStyle.muted)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(LedgerStyle.background, in: RoundedRectangle(cornerRadius: 7))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(matches.prefix(12), id: \.self) { code in
                        Button {
                            posting.currency.wrappedValue = code
                            currencyPickerPostingID = nil
                        } label: {
                            Text(verbatim: code)
                                .font(.system(.caption, design: .monospaced).weight(code == posting.wrappedValue.currency ? .semibold : .regular))
                                .foregroundStyle(code == posting.wrappedValue.currency ? LedgerStyle.accent : LedgerStyle.ink)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(code == posting.wrappedValue.currency ? LedgerStyle.accentTint : LedgerStyle.inset, in: Capsule())
                        }
                        .buttonStyle(LedgerPress())
                    }
                }
            }
        }
        .padding(.leading, 30)
        .padding(.trailing, 12)
        .padding(.bottom, 8)
    }

    private var metadataPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("METADATA")
                .font(.caption2.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(LedgerStyle.muted)
                .padding(.horizontal, 2)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(draft.metaDisplay, id: \.self) { meta in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: meta.key + ":")
                            .font(.system(.caption, design: .monospaced).weight(.medium))
                            .foregroundStyle(LedgerStyle.muted)
                        Text(verbatim: meta.value)
                            .font(.caption)
                            .foregroundStyle(LedgerStyle.ink)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ledgerPanel(radius: 10)
        }
    }

    private func directiveEditorPanel(status: ImportDraftItem.ValidationStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("BEANCOUNT DIRECTIVE")
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(LedgerStyle.muted)
                Spacer()
                statusBadge(status)
            }
            TextEditor(text: $draft.rawDirective)
                .font(.system(.footnote, design: .monospaced))
                .focused($focus, equals: .directive)
                .frame(minHeight: 160)
                .padding(8)
                .ledgerPanel(radius: 10)
        }
    }

    private func accountBinding(_ posting: Binding<ImportDraftPosting>) -> Binding<String> {
        let id = posting.wrappedValue.id
        return Binding {
            accountQueries[id] ?? posting.account.wrappedValue
        } set: { newValue in
            accountQueries[id] = newValue
            posting.account.wrappedValue = newValue
        }
    }

    private func commitTagInput() {
        let trimmed = tagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let normalized = LedgerDraft.normalizeTag(trimmed) else { return }
        if !draft.tags.contains(normalized) {
            draft.tags.append(normalized)
        }
        tagInput = ""
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(LedgerStyle.muted)
            .frame(width: 48, alignment: .leading)
    }

    @ViewBuilder
    private func statusBadge(_ status: ImportDraftItem.ValidationStatus) -> some View {
        switch status {
        case .valid:
            pill("Balanced", ink: LedgerStyle.positive, fill: LedgerStyle.mint)
        case .autoBalanced:
            pill("Auto-balanced", ink: LedgerStyle.accent, fill: LedgerStyle.accentTint)
        case .needsBooking:
            pill("Books on save", ink: LedgerStyle.accent, fill: LedgerStyle.accentTint)
        case .invalid(let msg):
            pill(msg, ink: LedgerStyle.clay, fill: LedgerStyle.peach)
        case .unbalanced(let totals):
            let desc = totals.amounts(preferred: defaultCurrency)
                .map { format.amount($0, signed: true) }
                .joined(separator: ", ")
            pill("Off by \(desc)", ink: LedgerStyle.clay, fill: LedgerStyle.peach)
        }
    }

    private func pill(_ text: String, ink: Color, fill: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(ink)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(fill, in: Capsule())
    }

    @ViewBuilder
    private func suggestionList(_ items: [String], title: String, onPick: @escaping (String) -> Void) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                LedgerRule(opacity: 0.7)
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(LedgerStyle.faint)
                    .padding(.horizontal, 12)
                    .padding(.top, 7)
                    .padding(.bottom, 3)
                ForEach(items, id: \.self) { name in
                    Button { onPick(name) } label: {
                        HStack {
                            LedgerAccountPath(path: name)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(LedgerStyle.accent)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(LedgerPress())
                    if name != items.last {
                        LedgerRule(opacity: 0.5).padding(.leading, 12)
                    }
                }
            }
            .background(LedgerStyle.background.opacity(0.55))
        }
    }
}
