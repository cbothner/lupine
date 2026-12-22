import SwiftUI

struct TransactionForm: View {
    private enum Field: Hashable { case payee, memo, tag, account(UUID), amount(UUID), currency(UUID), annotation(UUID) }

    let document: LedgerDocument
    let sample: Bool
    let save: (LedgerFiles.Change) async throws -> Void
    private let editingSource: LedgerSource?
    private let formTitle: String
    private let autoFocusPayee: Bool
    private let metadataLines: [String]
    private let onCancel: (() -> Void)?
    private let onSaved: (() -> Void)?
    private let defaultCurrency: String
    private let suggestions: LedgerEntrySuggestions

    @State private var date: Date
    @State private var flag: String
    @State private var postings: [LedgerDraftPosting]
    @State private var expandedAnnotations: Set<UUID>
    @State private var accountQueries: [UUID: String] = [:]
    @State private var currencyPickerPostingID: UUID?
    @State private var payee: String
    @State private var memo: String
    @State private var tags: [String]
    @State private var tagInput = ""
    @State private var showingTags: Bool
    @State private var file: String
    @State private var error: String?
    @State private var saving = false
    @State private var confirmingDelete = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?

    init(document: LedgerDocument, sample: Bool, account: String?,
         save: @escaping (LedgerFiles.Change) async throws -> Void) {
        let initial = LedgerDraft.initialPostings(in: document, context: account, date: .now)
        self.init(
            document: document,
            sample: sample,
            editingSource: nil,
            title: "New Transaction",
            autoFocusPayee: true,
            flag: "*",
            date: LedgerDates.calendar.startOfDay(for: .now),
            payee: "",
            memo: "",
            tags: [],
            postings: initial,
            metadataLines: [],
            file: document.root,
            onCancel: nil,
            onSaved: nil,
            save: save
        )
    }

    init(document: LedgerDocument, sample: Bool, duplicating transaction: LedgerTransaction, today: Date = .now,
         onCancel: (() -> Void)? = nil, onSaved: (() -> Void)? = nil,
         save: @escaping (LedgerFiles.Change) async throws -> Void) {
        let separator = Locale.current.decimalSeparator ?? "."
        let draft = LedgerDraft.duplicate(of: transaction, in: document, today: today, decimalSeparator: separator)
        self.init(
            document: document,
            sample: sample,
            editingSource: nil,
            title: "Duplicate Transaction",
            autoFocusPayee: false,
            flag: draft.flag,
            date: draft.date,
            payee: draft.payee,
            memo: draft.memo,
            tags: draft.tags,
            postings: draft.postings,
            metadataLines: [],
            file: draft.file,
            onCancel: onCancel,
            onSaved: onSaved,
            save: save
        )
    }

    init(document: LedgerDocument, sample: Bool, editing transaction: LedgerTransaction, source: LedgerSource,
         onCancel: (() -> Void)? = nil, onSaved: (() -> Void)? = nil,
         save: @escaping (LedgerFiles.Change) async throws -> Void) {
        let separator = Locale.current.decimalSeparator ?? "."
        let initial = LedgerDraft.postings(from: transaction, in: document, decimalSeparator: separator)
        self.init(
            document: document,
            sample: sample,
            editingSource: source,
            title: "Edit Transaction",
            autoFocusPayee: false,
            flag: transaction.flag,
            date: transaction.date,
            payee: transaction.payee,
            memo: transaction.narration,
            tags: transaction.tags,
            postings: initial,
            metadataLines: LedgerDraft.metadataLines(from: source),
            file: source.path,
            onCancel: onCancel,
            onSaved: onSaved,
            save: save
        )
    }

    private init(document: LedgerDocument, sample: Bool, editingSource: LedgerSource?, title: String,
                 autoFocusPayee: Bool, flag: String, date: Date, payee: String, memo: String,
                 tags: [String], postings: [LedgerDraftPosting], metadataLines: [String], file: String,
                 onCancel: (() -> Void)?, onSaved: (() -> Void)?,
                 save: @escaping (LedgerFiles.Change) async throws -> Void) {
        self.document = document
        self.sample = sample
        self.editingSource = editingSource
        self.formTitle = title
        self.autoFocusPayee = autoFocusPayee
        self.metadataLines = metadataLines
        self.onCancel = onCancel
        self.onSaved = onSaved
        self.save = save
        let currency = postings.first?.currency ?? document.operatingCurrencies.first ?? "CAD"
        defaultCurrency = currency
        _date = State(initialValue: date)
        _flag = State(initialValue: flag)
        _postings = State(initialValue: postings)
        _expandedAnnotations = State(initialValue: Set(postings.filter { !$0.annotation.isEmpty }.map(\.id)))
        _payee = State(initialValue: payee)
        _memo = State(initialValue: memo)
        _tags = State(initialValue: tags)
        _showingTags = State(initialValue: !tags.isEmpty)
        _file = State(initialValue: file)
        suggestions = LedgerEntrySuggestions(document: document)
    }

    private var decimalSeparator: String { Locale.current.decimalSeparator ?? "." }

    private var pendingTagValid: Bool {
        tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || LedgerDraft.normalizeTag(tagInput) != nil
    }

    private func openAccount(_ name: String?) -> LedgerAccount? {
        let day = LedgerDates.calendar.startOfDay(for: date)
        return name.flatMap { document.accounts[$0] }.flatMap { $0.isOpen(on: day) ? $0 : nil }
    }

    private var accountsValid: Bool {
        postings.allSatisfy { posting in
            guard let account = openAccount(posting.account) else { return false }
            return posting.isAutoAmount || account.accepts(posting.currency)
        }
    }

    var body: some View {
        let status = LedgerDraft.status(postings, decimalSeparator: decimalSeparator, booking: document.booking)
        let fill = accountsValid ? LedgerDraft.fill(postings, decimalSeparator: decimalSeparator) : nil
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            headerSection
                            if !showingTags && tags.isEmpty {
                                addTagButton
                            }
                        }
                        postingsSection(status: status, fill: fill)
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
                        HStack(alignment: .center, spacing: 10) {
                            destination
                            Spacer(minLength: 8)
                            if editingSource != nil {
                                deleteButton
                            }
                        }
                    }
                    .padding(LedgerStyle.margin)
                    .frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: focus) { old, field in
                    if old == .tag && field != .tag {
                        if LedgerDraft.normalizeTag(tagInput) != nil {
                            commitTagInput()
                        }
                        if tags.isEmpty && tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            showingTags = false
                        }
                    }
                    if let activeCurrencyID = currencyPickerPostingID {
                        if field != .currency(activeCurrencyID) && field != nil {
                            currencyPickerPostingID = nil
                        }
                    }
                    if case .account(let id) = field,
                       let idx = postings.firstIndex(where: { $0.id == id }),
                       let current = accountQueries[id] ?? postings[idx].account,
                       current.uppercased().contains(":FIXME") {
                        accountQueries[id] = nil
                        postings[idx].account = nil
                    }
                    if let field, field != .payee {
                        let target: Field = if case .currency(let id) = field { .account(id) } else { field }
                        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(target, anchor: .top) }
                    }
                }
                .onChange(of: currencyPickerPostingID) { _, id in
                    if let id {
                        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(Field.account(id), anchor: .top) }
                    }
                }
                #if os(iOS)
                .safeAreaInset(edge: .bottom, spacing: 0) { keyboardBar }
                .task {
                    guard autoFocusPayee else { return }
                    // The sheet's text fields can't become first responder during presentation.
                    try? await Task.sleep(for: .milliseconds(350))
                    if !Task.isCancelled, focus == nil { focus = .payee }
                }
                #else
                .defaultFocus($focus, autoFocusPayee ? .payee : nil)
                #endif
            }
            .scrollDismissesKeyboard(.never)
            .foregroundStyle(LedgerStyle.ink)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle(formTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if let onCancel { onCancel() } else { dismiss() }
                    }
                    .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    LedgerSaveToolbarButton(
                        saving: saving,
                        disabled: !status.canSave || !accountsValid || !pendingTagValid,
                        action: submit
                    )
                }
            }
            .disabled(saving)
        }
        .tint(LedgerStyle.accent)
        .interactiveDismissDisabled(saving)
        .alert("Delete Transaction?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive, action: deleteTransaction)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the transaction from \(editingSource?.path ?? file).")
        }
    }

    private var headerSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                fieldLabel("Date")
                DatePicker("Date", selection: $date, displayedComponents: .date)
                    .labelsHidden()
                    .fixedSize()
                Spacer(minLength: 8)
                LedgerFlagButton(selection: $flag)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)

            LedgerRule().padding(.leading, 12)

            HStack(spacing: 10) {
                fieldLabel("Payee")
                TextField("Optional", text: $payee)
                    .font(.subheadline)
                    .focused($focus, equals: .payee)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .onSubmit { focus = .memo }
                if focus == .payee && !payee.isEmpty {
                    Button {
                        payee = ""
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
                let matches = suggestions.payeeMatches(payee).filter { $0 != payee }
                suggestionRows(matches, title: hasQuery(payee) ? "Matching payees" : "Recent payees") { name in
                    payee = name
                    focus = .memo
                }
            }

            LedgerRule().padding(.leading, 12)

            HStack(spacing: 10) {
                fieldLabel("Memo")
                TextField("Narration", text: $memo)
                    .font(.subheadline)
                    .focused($focus, equals: .memo)
                    .submitLabel(.next)
                    .onSubmit { focusPosting(at: postings.startIndex) }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .id(Field.memo)

            if showingTags || !tags.isEmpty {
                LedgerRule().padding(.leading, 12)
                tagsRow
                if focus == .tag {
                    let matches = suggestions.tagMatches(tagInput).filter { !tags.contains($0) }
                    suggestionRows(matches, title: hasQuery(tagInput) ? "Matching tags" : "Recent tags") { tag in
                        addTag(tag)
                        tagInput = ""
                        focus = nil
                    }
                }
            }
        }
        .ledgerPanel(radius: 10)
    }

    private var addTagButton: some View {
        Button {
            showingTags = true
            focus = .tag
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "number")
                    .font(.caption2.weight(.semibold))
                Text("Add tag")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(LedgerStyle.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle().inset(by: -6))
        }
        .buttonStyle(LedgerPress())
    }

    private var tagsRow: some View {
        HStack(alignment: .top, spacing: 10) {
            fieldLabel("Tags")
                .padding(.top, 11)
            VStack(alignment: .leading, spacing: 6) {
                if !tags.isEmpty {
                    LedgerFlowLayout(spacing: 6, lineSpacing: 5) {
                        ForEach(tags, id: \.self) { tag in
                            Button {
                                tags.removeAll { $0 == tag }
                                if tags.isEmpty && tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && focus != .tag {
                                    showingTags = false
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: tag)
                                        .font(.system(.caption, design: .monospaced).weight(.medium))
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .opacity(0.75)
                                }
                                .foregroundStyle(LedgerStyle.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(LedgerStyle.accentTint, in: Capsule())
                                .contentShape(Rectangle().inset(by: -4))
                            }
                            .buttonStyle(LedgerPress())
                            .accessibilityLabel("Remove tag \(tag)")
                        }
                    }
                    .padding(.top, 8)
                }

                HStack(spacing: 6) {
                    TextField(tags.isEmpty ? "#tag" : "Add another", text: $tagInput)
                        .font(.system(.footnote, design: .monospaced))
                        .focused($focus, equals: .tag)
                        .ledgerCodeInput()
                        .submitLabel(.done)
                        .onSubmit {
                            commitTagInput()
                            focus = nil
                        }
                        .onChange(of: tagInput) { _, new in
                            if let split = new.firstIndex(where: { $0 == " " || $0 == "," }) {
                                let head = String(new[..<split])
                                let tail = String(new[new.index(after: split)...])
                                if head.isEmpty {
                                    tagInput = tail
                                } else if let normalized = LedgerDraft.normalizeTag(head) {
                                    addTag(normalized)
                                    tagInput = tail.trimmingCharacters(in: .whitespaces)
                                }
                            }
                        }
                        .accessibilityLabel("Tag")

                    if let normalized = LedgerDraft.normalizeTag(tagInput), !tags.contains(normalized) {
                        Button("Add") {
                            commitTagInput()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LedgerStyle.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 6))
                        .buttonStyle(LedgerPress())
                    }
                }
                .frame(minHeight: tags.isEmpty ? 40 : 30)

                if !pendingTagValid {
                    Text("Use letters, numbers, -, _, /, or .")
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.clay)
                        .padding(.bottom, 6)
                }
            }
            .padding(.bottom, tags.isEmpty || !pendingTagValid ? 0 : 4)
        }
        .padding(.horizontal, 12)
        .id(Field.tag)
    }

    private func addTag(_ tag: String) {
        guard let normalized = LedgerDraft.normalizeTag(tag), !tags.contains(normalized) else { return }
        tags.append(normalized)
    }

    private func commitTagInput() {
        let trimmed = tagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let normalized = LedgerDraft.normalizeTag(trimmed) else { return }
        addTag(normalized)
        tagInput = ""
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(LedgerStyle.muted)
            .frame(width: 48, alignment: .leading)
    }

    private func postingsSection(status: LedgerDraft.Status, fill: (id: UUID, amount: Decimal)?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("POSTINGS")
                    .font(.caption2.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(LedgerStyle.muted)
                Spacer(minLength: 4)
                balanceBadge(status)
            }
            .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(postings) { posting in
                    if posting.id != postings.first?.id { LedgerRule() }
                    postingRow(
                        postingBinding(for: posting),
                        remainder: fill?.id == posting.id ? fill?.amount : nil,
                        isAutoBalancedLeg: status == .autoBalanced && posting.isAutoAmount
                    )
                }
                LedgerRule()
                Button {
                    let added = LedgerDraftPosting(currency: postings.last?.currency ?? defaultCurrency)
                    postings.append(added)
                    focus = .account(added.id)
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

    private func postingRow(_ posting: Binding<LedgerDraftPosting>, remainder: Decimal?, isAutoBalancedLeg: Bool) -> some View {
        let id = posting.wrappedValue.id
        let account = posting.wrappedValue.account
        let validAccount = openAccount(account) != nil
        let negative = posting.wrappedValue.negative

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(verbatim: isAutoBalancedLeg ? "≈" : (negative ? "↓" : "↑"))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isAutoBalancedLeg ? LedgerStyle.muted : (negative ? LedgerStyle.clay : LedgerStyle.positive))
                    .frame(width: 12, alignment: .center)
                    .accessibilityHidden(true)

                TextField("Account", text: accountInput(posting))
                    .font(.footnote.weight(validAccount ? .medium : .regular))
                    .foregroundStyle(LedgerStyle.ink)
                    .ledgerCodeInput()
                    .focused($focus, equals: .account(id))
                    .submitLabel(.next)
                    .onSubmit { submitAccount(id) }
                    .accessibilityLabel("Posting account")

                if focus == .account(id), account != nil || !(accountQueries[id] ?? "").isEmpty {
                    Button {
                        accountQueries[id] = nil
                        posting.account.wrappedValue = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(LedgerStyle.faint)
                            .frame(width: 28, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityLabel("Clear account search")
                }

                Menu {
                    if expandedAnnotations.contains(id) {
                        Button("Remove Price or Cost", role: .destructive) {
                            if focus == .annotation(id) { focus = .amount(id) }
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
                            if focus == .annotation(id) { focus = .amount(id) }
                            posting.quantity.wrappedValue = ""
                            posting.annotation.wrappedValue = ""
                            expandedAnnotations.remove(id)
                        }
                    }
                    if postings.count > 2 {
                        Button("Remove Posting", role: .destructive) { removePosting(id) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LedgerStyle.faint)
                        .frame(width: 28, height: 34)
                        .contentShape(Rectangle().inset(by: -6))
                }
                .accessibilityLabel("Posting options")
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .frame(minHeight: 36)
            .id(Field.account(id))

            if focus == .account(id), !validAccount {
                let query = accountQueries[id] ?? account ?? ""
                let matches = suggestions.accountMatches(query, on: date)
                if matches.isEmpty {
                    Text(hasQuery(query) ? "No matching accounts for this date" : "No open accounts for this date")
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.muted)
                        .padding(.horizontal, 30)
                        .padding(.vertical, 6)
                } else {
                    suggestionRows(matches, title: hasQuery(query) ? "Matching accounts" : "Suggested accounts",
                                   firstOnReturn: hasQuery(query)) { selectAccount($0, for: id) }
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
                        .contentShape(Rectangle().inset(by: -6))
                }
                .buttonStyle(LedgerPress())
                .accessibilityLabel(negative ? "Negative amount" : "Positive amount")
                .accessibilityHint("Switch sign")

                TextField(isAutoBalancedLeg ? "Auto-balance" : "0.00", text: posting.quantity)
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .focused($focus, equals: .amount(id))
                    .ledgerDecimalInput()
                    .accessibilityLabel("Posting amount")
                    .submitLabel(amountContinues(id) ? .next : .done)
                    .onSubmit { advanceAfterAmount(id) }
                    .onChange(of: posting.quantity.wrappedValue) { _, new in
                        if let sign = new.first, ["-", "−", "+"].contains(sign) {
                            posting.negative.wrappedValue = sign != "+"
                            posting.quantity.wrappedValue = String(new.dropFirst())
                        }
                    }

                currencyPicker(for: posting.wrappedValue)
            }
            .padding(.leading, 30)
            .padding(.trailing, 12)
            .padding(.bottom, (currencyPickerPostingID == id || remainder != nil || expandedAnnotations.contains(id)) ? 6 : 9)
            .padding(.top, 2)
            .id(Field.amount(id))

            if currencyPickerPostingID == id {
                inlineCurrencyPicker(for: posting.wrappedValue)
            }

            if let remainder {
                fillButton(remainder, for: posting)
                    .padding(.leading, 30)
                    .padding(.trailing, 12)
                    .padding(.bottom, expandedAnnotations.contains(id) ? 6 : 9)
            }

            if expandedAnnotations.contains(id) {
                TextField("@ price or {cost}", text: posting.annotation)
                    .font(.system(.caption, design: .monospaced))
                    .focused($focus, equals: .annotation(id))
                    .ledgerCodeInput()
                    .accessibilityLabel("Beancount price or lot cost")
                    .submitLabel(postings.last?.id == id ? .done : .next)
                    .onSubmit { advancePastPosting(id) }
                    .padding(.leading, 30)
                    .padding(.trailing, 12)
                    .padding(.bottom, 9)
                    .frame(minHeight: 30)
                    .id(Field.annotation(id))
            }
        }
    }

    private func postingBinding(for posting: LedgerDraftPosting) -> Binding<LedgerDraftPosting> {
        Binding {
            postings.first(where: { $0.id == posting.id }) ?? posting
        } set: { value in
            if let index = postings.firstIndex(where: { $0.id == posting.id }) { postings[index] = value }
        }
    }

    private func accountInput(_ posting: Binding<LedgerDraftPosting>) -> Binding<String> {
        let id = posting.wrappedValue.id
        return Binding {
            accountQueries[id] ?? posting.account.wrappedValue ?? ""
        } set: { text in
            guard text != posting.account.wrappedValue else { return }
            accountQueries[id] = text
            if posting.account.wrappedValue != nil { posting.account.wrappedValue = nil }
        }
    }

    private func submitAccount(_ id: UUID) {
        guard let posting = postings.first(where: { $0.id == id }) else { return }
        if openAccount(posting.account) != nil {
            focus = .amount(id)
        } else if let query = accountQueries[id], hasQuery(query),
                  let match = suggestions.accountMatches(query, on: date).first {
            selectAccount(match, for: id)
        }
    }

    private func selectAccount(_ name: String, for id: UUID) {
        guard let index = postings.firstIndex(where: { $0.id == id }), let account = openAccount(name) else { return }
        let noAmountsEntered = postings.allSatisfy {
            $0.quantity.trimmingCharacters(in: .whitespaces).isEmpty && $0.annotation.trimmingCharacters(in: .whitespaces).isEmpty
        }
        postings[index].account = name
        if !account.accepts(postings[index].currency),
           let currency = suggestions.inferredCurrency(for: name, preferred: defaultCurrency) {
            applyCurrency(currency, for: id, refocusAmount: false)
        } else if noAmountsEntered,
                  let inferred = suggestions.inferredCurrency(for: name, preferred: defaultCurrency),
                  inferred != postings[index].currency {
            applyCurrency(inferred, for: id, refocusAmount: false)
        }
        accountQueries[id] = nil
        focus = .amount(id)
    }

    private func applyCurrency(_ newCurrency: String, for id: UUID, refocusAmount: Bool = true) {
        guard let index = postings.firstIndex(where: { $0.id == id }) else { return }
        let oldCurrency = postings[index].currency
        postings[index].currency = newCurrency
        if oldCurrency != newCurrency {
            for i in postings.indices where i != index {
                let untouched = postings[i].quantity.trimmingCharacters(in: .whitespaces).isEmpty
                    && postings[i].annotation.trimmingCharacters(in: .whitespaces).isEmpty
                let allowed = openAccount(postings[i].account)?.accepts(newCurrency) ?? true
                if untouched && postings[i].currency == oldCurrency && allowed {
                    postings[i].currency = newCurrency
                }
            }
        }
        currencyPickerPostingID = nil
        if refocusAmount, postings[index].quantity.trimmingCharacters(in: .whitespaces).isEmpty {
            focus = .amount(id)
        }
    }

    private func focusPosting(at index: Int) {
        guard postings.indices.contains(index) else { focus = nil; return }
        let posting = postings[index]
        focus = openAccount(posting.account) == nil ? .account(posting.id) : .amount(posting.id)
    }

    private func amountContinues(_ id: UUID) -> Bool {
        expandedAnnotations.contains(id) || postings.last?.id != id
    }

    private func advanceAfterAmount(_ id: UUID) {
        if expandedAnnotations.contains(id) { focus = .annotation(id) }
        else { advancePastPosting(id) }
    }

    private func advancePastPosting(_ id: UUID) {
        guard let index = postings.firstIndex(where: { $0.id == id }) else { return }
        focusPosting(at: index + 1)
    }

    private func removePosting(_ id: UUID) {
        if focus == .account(id) || focus == .amount(id) || focus == .currency(id) || focus == .annotation(id) { focus = nil }
        if currencyPickerPostingID == id { currencyPickerPostingID = nil }
        postings.removeAll { $0.id == id }
        accountQueries[id] = nil
        expandedAnnotations.remove(id)
    }

    private func hasQuery(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace }
    }

    @ViewBuilder private func suggestionRows(_ names: [String], title: String, firstOnReturn: Bool = false,
                                             choose: @escaping (String) -> Void) -> some View {
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                LedgerRule(opacity: 0.7)
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(LedgerStyle.faint)
                    .padding(.horizontal, 12)
                    .padding(.top, 7)
                    .padding(.bottom, 3)
                    .accessibilityAddTraits(.isHeader)
                ForEach(names, id: \.self) { name in
                    Button { choose(name) } label: {
                        HStack(spacing: 8) {
                            LedgerAccountPath(path: name)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(LedgerStyle.accent)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            if firstOnReturn && name == names.first {
                                Image(systemName: "return")
                                    .font(.caption2)
                                    .foregroundStyle(LedgerStyle.faint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(LedgerPress())
                    if name != names.last {
                        LedgerRule(opacity: 0.5).padding(.leading, 12)
                    }
                }
            }
            .background(LedgerStyle.background.opacity(0.55))
        }
    }

    #if os(iOS)
    @ViewBuilder private var keyboardBar: some View {
        if let focus {
            HStack(spacing: 12) {
                Button {
                    self.focus = nil
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(minWidth: 44, minHeight: 40).contentShape(Rectangle())
                }
                .accessibilityLabel("Hide keyboard")

                Spacer()

                if case .amount(let id) = focus {
                    if let index = postings.firstIndex(where: { $0.id == id }) {
                        let posting = postings[index]
                        let restricted = posting.account.flatMap { document.accounts[$0]?.currencies } ?? []
                        if restricted.count != 1 {
                            Button {
                                openCurrencyPicker(for: id)
                            } label: {
                                HStack(spacing: 3) {
                                    Text(verbatim: posting.currency)
                                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 7.5, weight: .bold))
                                        .foregroundStyle(LedgerStyle.faint)
                                }
                                .foregroundStyle(LedgerStyle.ink)
                                .padding(.horizontal, 9)
                                .frame(height: 30)
                                .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .accessibilityLabel("Change currency, currently \(posting.currency)")
                        }
                        Button {
                            postings[index].negative.toggle()
                        } label: {
                            Text(verbatim: postings[index].negative ? "− / +" : "+ / −")
                                .font(.footnote.weight(.medium).monospaced())
                                .foregroundStyle(LedgerStyle.ink)
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .accessibilityLabel("Toggle sign")
                    }
                    Button(amountContinues(id) ? "Next" : "Done") { advanceAfterAmount(id) }
                        .fontWeight(.semibold)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 40)
                }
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

    private func fillButton(_ remainder: Decimal, for posting: Binding<LedgerDraftPosting>) -> some View {
        Button {
            posting.negative.wrappedValue = remainder < 0
            posting.quantity.wrappedValue = abs(remainder).description.replacingOccurrences(of: ".", with: decimalSeparator)
            advancePastPosting(posting.wrappedValue.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "equal").font(.caption2.weight(.bold))
                Text("Fill").font(.caption.weight(.semibold))
                LedgerAmountText(amount: .init(number: remainder, currency: posting.currency.wrappedValue),
                                 signed: true, tint: LedgerStyle.accent, font: .caption.weight(.semibold))
            }
            .foregroundStyle(LedgerStyle.accent)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle().inset(by: -4))
        }
        .buttonStyle(LedgerPress())
    }

    private func openCurrencyPicker(for id: UUID) {
        if currencyPickerPostingID == id {
            currencyPickerPostingID = nil
            if focus == .currency(id) { focus = nil }
        } else {
            currencyPickerPostingID = id
            focus = .currency(id)
        }
    }

    private func currencyPicker(for posting: LedgerDraftPosting) -> some View {
        let restricted = posting.account.flatMap { document.accounts[$0]?.currencies } ?? []
        let isLocked = restricted.count == 1
        let isOpen = currencyPickerPostingID == posting.id

        return Button {
            openCurrencyPicker(for: posting.id)
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: posting.currency)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                if !isLocked {
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(isOpen ? LedgerStyle.accent : LedgerStyle.faint)
                }
            }
            .foregroundStyle(isOpen ? LedgerStyle.accent : LedgerStyle.ink)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(isOpen ? LedgerStyle.accentTint : LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle().inset(by: -4))
        }
        .buttonStyle(LedgerPress())
        .disabled(isLocked)
        .accessibilityLabel("Posting currency: \(posting.currency)")
        .accessibilityHint(isLocked ? "Required by account" : (isOpen ? "Close currency picker" : "Choose or type a currency"))
    }

    private func inlineCurrencyPicker(for posting: LedgerDraftPosting) -> some View {
        let accountDetails = posting.account.flatMap { document.accounts[$0] }
        let restricted = accountDetails?.currencies ?? []
        let choices = suggestions.currencyChoices(
            for: posting.account,
            preferred: defaultCurrency,
            extra: postings.map(\.currency)
        )
        let recent = suggestions.recentCurrencies(for: posting.account)
        let siblingCurrencies = postings
            .filter { $0.id != posting.id }
            .map(\.currency)
            .filter { accountDetails?.accepts($0) ?? true }

        return PostingCurrencyPicker(
            current: posting.currency,
            accountLabel: posting.account.map(LedgerAccountNames.short),
            choices: choices,
            recentForAccount: recent,
            siblingCurrencies: siblingCurrencies,
            allowsCustom: restricted.isEmpty,
            searchFocus: $focus,
            focusValue: .currency(posting.id),
            select: { chosen in
                applyCurrency(chosen, for: posting.id)
            },
            close: {
                currencyPickerPostingID = nil
                if focus == .currency(posting.id) { focus = nil }
            }
        )
        .id(Field.currency(posting.id))
    }

    @ViewBuilder private func balanceBadge(_ status: LedgerDraft.Status) -> some View {
        switch status {
        case .incomplete:
            EmptyView()
        case .invalid:
            badgeLabel("Check amount", icon: "exclamationmark.circle", tint: LedgerStyle.clay)
        case .balanced, .autoBalanced, .needsBooking:
            if !accountsValid {
                badgeLabel("Check accounts", icon: "exclamationmark.circle", tint: LedgerStyle.clay)
            } else if status == .balanced {
                badgeLabel("Balanced", icon: "checkmark", tint: LedgerStyle.positive)
            } else if status == .autoBalanced {
                badgeLabel("Auto-balanced", icon: "equal.circle", tint: LedgerStyle.accent)
            } else {
                badgeLabel("Lots checked on save", icon: "equal.circle", tint: LedgerStyle.muted)
            }
        case .unbalanced(let totals):
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("Off by")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(LedgerStyle.clay)
                if let first = totals.amounts(preferred: defaultCurrency).first {
                    LedgerAmountText(amount: first, showCode: true, signed: true, tint: LedgerStyle.clay, quiet: true)
                }
            }
        }
    }

    private func badgeLabel(_ title: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2.weight(.semibold))
            Text(title).font(.caption2.weight(.medium))
        }
        .foregroundStyle(tint)
    }

    private var destination: some View {
        HStack(spacing: 6) {
            Image(systemName: sample ? "book.closed" : "doc.text").accessibilityHidden(true)
            if let source = editingSource {
                Text(verbatim: sample ? "Sample ledger" : "\(source.path):\(source.line)")
            } else if document.files.count > 1 && !sample {
                Menu {
                    Picker("Save to", selection: $file) { ForEach(document.files, id: \.self) { Text(verbatim: $0).tag($0) } }
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: file)
                        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                    }
                }
                .accessibilityLabel("Save to \(file)")
            } else {
                Text(verbatim: sample ? "Sample ledger" : file)
            }
        }
        .font(.system(.caption2, design: .monospaced))
        .foregroundStyle(LedgerStyle.faint)
        .padding(.leading, 2)
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            focus = nil
            confirmingDelete = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "trash")
                    .font(.caption2.weight(.medium))
                Text("Delete")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(LedgerStyle.clay)
            .padding(.trailing, 2)
            .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(LedgerPress())
        .disabled(saving)
        .accessibilityLabel("Delete transaction")
    }

    private func deleteTransaction() {
        guard !saving, let source = editingSource else { return }
        focus = nil
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await save(.delete(source: source))
                if let onSaved { onSaved() } else { dismiss() }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func submit() {
        guard !saving, accountsValid,
              LedgerDraft.status(postings, decimalSeparator: decimalSeparator, booking: document.booking).canSave,
              pendingTagValid else { return }
        var effectiveTags = tags
        let trimmedTag = tagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTag.isEmpty {
            guard let normalized = LedgerDraft.normalizeTag(trimmedTag) else { return }
            if !effectiveTags.contains(normalized) { effectiveTags.append(normalized) }
        }
        guard let text = LedgerDraft.formatTransaction(
            date: date,
            flag: flag,
            payee: payee,
            memo: memo,
            tags: effectiveTags,
            postings: postings,
            metadataLines: metadataLines,
            decimalSeparator: decimalSeparator
        ) else { return }
        let change: LedgerFiles.Change = editingSource.map { .replace(source: $0, text: text) }
            ?? .append(path: file, text: text)
        focus = nil
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await save(change)
                if let onSaved { onSaved() } else { dismiss() }
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct LedgerFlagButton: View {
    @Binding var selection: String

    private var title: String? {
        switch selection {
        case "*": "Cleared"
        case "!": "Pending"
        case "X": "Scheduled"
        case "P": "Padding"
        case "S": "Summarize"
        case "T": "Transfer"
        case "C": "Conversion"
        case "U": "Unrealized"
        case "R": "Returns"
        case "M": "Merge"
        case "?": "Unverified"
        case "&": "Linked"
        case "%": "Percent"
        default: nil
        }
    }

    private var badgeColor: Color {
        switch selection {
        case "*": LedgerStyle.positive
        case "!": LedgerStyle.clay
        case "X": LedgerStyle.accent
        default: LedgerStyle.muted
        }
    }

    private var textColor: Color {
        switch selection {
        case "!": LedgerStyle.clay
        case "X": LedgerStyle.accent
        default: LedgerStyle.ink
        }
    }

    private var backgroundColor: Color {
        switch selection {
        case "!": LedgerStyle.peach
        case "X": LedgerStyle.accentTint
        default: LedgerStyle.inset
        }
    }

    var body: some View {
        let label = title
        Button {
            selection = (selection == "*") ? "!" : "*"
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: selection)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(LedgerStyle.background)
                    .frame(width: 18, height: 18)
                    .background(badgeColor, in: Circle())
                if let label {
                    Text(verbatim: label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(textColor)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, label == nil ? 6 : 10)
            .frame(height: 30)
            .background(backgroundColor, in: Capsule())
            .contentShape(Rectangle().inset(by: -6))
        }
        .buttonStyle(LedgerPress())
        .fixedSize()
        .accessibilityLabel("Flag: \(label ?? selection)")
        .accessibilityHint(selection == "*" ? "Switch to Pending" : "Switch to Cleared")
    }
}

private struct PostingCurrencyPicker<FocusField: Hashable>: View {
    let current: String
    let accountLabel: String?
    let choices: [String]
    let recentForAccount: [String]
    let siblingCurrencies: [String]
    let allowsCustom: Bool
    var searchFocus: FocusState<FocusField?>.Binding
    let focusValue: FocusField
    let select: (String) -> Void
    let close: () -> Void

    @State private var query = ""

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matches: [String] {
        LedgerEntrySuggestions.currencyMatches(trimmedQuery, in: choices)
    }

    private var customCandidate: String? {
        guard allowsCustom,
              let code = LedgerEntrySuggestions.normalizeCurrency(trimmedQuery),
              !choices.contains(code) else { return nil }
        return code
    }

    private var quickPicks: [String] {
        guard choices.count > 4 else { return [] }
        var picks: [String] = []
        var seen: Set<String> = []
        func append(_ code: String) {
            guard picks.count < 5, seen.insert(code).inserted else { return }
            picks.append(code)
        }
        for code in siblingCurrencies where choices.contains(code) { append(code) }
        for code in choices where LedgerFormat.isMoney(code) { append(code) }
        return picks.count > 1 ? picks : []
    }

    private var accountRecentSection: [String] {
        guard !recentForAccount.isEmpty, recentForAccount.count < choices.count else { return [] }
        return Array(recentForAccount.prefix(4))
    }

    private var cashChoices: [String] { choices.filter { LedgerFormat.isMoney($0) } }
    private var commodityChoices: [String] { choices.filter { !LedgerFormat.isMoney($0) } }

    var body: some View {
        let isSearching = !trimmedQuery.isEmpty
        let filtered = matches
        let custom = customCandidate
        let quick = isSearching ? [] : quickPicks
        let rowHeight: CGFloat = 36
        let searchRowCount = filtered.count + (custom != nil ? 1 : 0)
        let browseRowCount = choices.count + accountRecentSection.count
            + (accountRecentSection.isEmpty ? 0 : 1)
            + (!cashChoices.isEmpty && !commodityChoices.isEmpty ? 2 : 0)
        let needsScroll = isSearching ? searchRowCount > 6 : browseRowCount > 6

        VStack(alignment: .leading, spacing: 0) {
            LedgerRule(opacity: 0.7)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                        .accessibilityHidden(true)
                    TextField(allowsCustom ? "Search or type code" : "Filter currencies", text: $query)
                        .font(.system(.caption, design: .monospaced))
                        .focused(searchFocus, equals: focusValue)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.characters)
                        #endif
                        .submitLabel(.done)
                        .onSubmit(commitTyped)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(LedgerStyle.faint)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear currency search")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 7))

                Button("Done", action: close)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LedgerStyle.accent)
                    .buttonStyle(LedgerPress())
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, quick.isEmpty ? 8 : 7)

            if !quick.isEmpty {
                LedgerFlowLayout(spacing: 6, lineSpacing: 5) {
                    ForEach(quick, id: \.self) { code in
                        let isSelected = code == current
                        Button { select(code) } label: {
                            Text(verbatim: code)
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                .foregroundStyle(isSelected ? LedgerStyle.accent : LedgerStyle.ink)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4.5)
                                .background(isSelected ? LedgerStyle.accentTint : LedgerStyle.surface, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isSelected ? LedgerStyle.accent.opacity(0.45) : LedgerStyle.line, lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                )
                        }
                        .buttonStyle(LedgerPress())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            LedgerRule(opacity: 0.6)

            if needsScroll {
                ScrollView {
                    listContent(isSearching: isSearching, filtered: filtered, custom: custom, rowHeight: rowHeight)
                }
                .frame(height: 216)
            } else {
                listContent(isSearching: isSearching, filtered: filtered, custom: custom, rowHeight: rowHeight)
            }
        }
        .background(LedgerStyle.background.opacity(0.65))
    }

    @ViewBuilder
    private func listContent(isSearching: Bool, filtered: [String], custom: String?, rowHeight: CGFloat) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if isSearching {
                if filtered.isEmpty && custom == nil {
                    Text(invalidQueryHint)
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.muted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else {
                    ForEach(filtered, id: \.self) { code in
                        currencyRow(code, showReturn: code == filtered.first, rowHeight: rowHeight)
                        if code != filtered.last || custom != nil {
                            LedgerRule(opacity: 0.5).padding(.leading, 12)
                        }
                    }
                    if let custom {
                        Button { select(custom) } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(LedgerStyle.accent)
                                    .accessibilityHidden(true)
                                Text("Use ")
                                    .font(.caption)
                                    .foregroundStyle(LedgerStyle.muted)
                                + Text(verbatim: custom)
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(LedgerStyle.accent)
                                Spacer(minLength: 4)
                                if filtered.isEmpty {
                                    Image(systemName: "return")
                                        .font(.caption2)
                                        .foregroundStyle(LedgerStyle.faint)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: rowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(LedgerPress())
                    }
                }
            } else {
                let recent = accountRecentSection
                let cash = cashChoices
                let commodities = commodityChoices
                let showKindHeaders = !cash.isEmpty && !commodities.isEmpty

                if !recent.isEmpty {
                    sectionHeader(accountLabel.map { "Used in \($0)" } ?? "Recent for account")
                    ForEach(recent, id: \.self) { code in
                        currencyRow(code, showReturn: false, rowHeight: rowHeight)
                        if code != recent.last {
                            LedgerRule(opacity: 0.5).padding(.leading, 12)
                        }
                    }
                    LedgerRule(opacity: 0.8)
                }

                if showKindHeaders {
                    sectionHeader("Cash")
                    ForEach(cash, id: \.self) { code in
                        currencyRow(code, showReturn: false, rowHeight: rowHeight)
                        if code != cash.last {
                            LedgerRule(opacity: 0.5).padding(.leading, 12)
                        }
                    }
                    LedgerRule(opacity: 0.8)
                    sectionHeader("Commodities")
                    ForEach(commodities, id: \.self) { code in
                        currencyRow(code, showReturn: false, rowHeight: rowHeight)
                        if code != commodities.last {
                            LedgerRule(opacity: 0.5).padding(.leading, 12)
                        }
                    }
                } else {
                    ForEach(choices, id: \.self) { code in
                        currencyRow(code, showReturn: false, rowHeight: rowHeight)
                        if code != choices.last {
                            LedgerRule(opacity: 0.5).padding(.leading, 12)
                        }
                    }
                }
            }
        }
    }

    private var invalidQueryHint: String {
        if !allowsCustom {
            return "Account accepts \(choices.joined(separator: ", "))"
        }
        return "Start with a letter (A–Z, 0–9, ., _, -)"
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(LedgerStyle.faint)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }

    private func currencyRow(_ code: String, showReturn: Bool, rowHeight: CGFloat) -> some View {
        let isSelected = code == current
        let isFiat = LedgerFormat.isMoney(code)
        return Button { select(code) } label: {
            HStack(spacing: 8) {
                Text(verbatim: code)
                    .font(.system(.caption, design: .monospaced).weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? LedgerStyle.accent : (isFiat ? LedgerStyle.ink : LedgerStyle.muted))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if showReturn {
                    Image(systemName: "return")
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                        .accessibilityHidden(true)
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(LedgerStyle.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(LedgerPress())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func commitTyped() {
        if let first = matches.first {
            select(first)
        } else if let custom = customCandidate {
            select(custom)
        }
    }
}

private extension View {
    func ledgerDecimalInput() -> some View {
        #if os(iOS)
        keyboardType(.decimalPad)
        #else
        self
        #endif
    }
}

struct BalanceAssertionForm: View {
    private enum Field: Hashable { case account, amount, currency, tolerance }

    let document: LedgerDocument
    let sample: Bool
    let save: (LedgerFiles.Change) async throws -> Void
    private let defaultCurrency: String
    private let suggestions: LedgerEntrySuggestions

    @State private var date: Date
    @State private var account: String?
    @State private var accountQuery: String
    @State private var quantity = ""
    @State private var negative: Bool
    @State private var currency: String
    @State private var showingCurrencyPicker = false
    @State private var tolerance = ""
    @State private var showingTolerance = false
    @State private var file: String
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?

    init(document: LedgerDocument, sample: Bool, account: String?, today: Date,
         save: @escaping (LedgerFiles.Change) async throws -> Void) {
        self.document = document
        self.sample = sample
        self.save = save
        let defaultDate = LedgerDates.adding(1, to: LedgerDates.calendar.startOfDay(for: today))
        let initial = LedgerDraft.initialBalanceAccount(in: document, context: account, date: defaultDate)
        let initialNegative: Bool
        if let acc = initial.account {
            let actual = LedgerDraft.ledgerBalance(for: acc, currency: initial.currency, before: defaultDate, in: document)
            initialNegative = actual < 0 || (actual == 0 && document.category(of: acc)?.displaySign == -1)
        } else {
            initialNegative = false
        }
        defaultCurrency = initial.currency
        suggestions = LedgerEntrySuggestions(document: document)
        _date = State(initialValue: defaultDate)
        _account = State(initialValue: initial.account)
        _accountQuery = State(initialValue: initial.account ?? "")
        _negative = State(initialValue: initialNegative)
        _currency = State(initialValue: initial.currency)
        _file = State(initialValue: document.root)
    }

    private var decimalSeparator: String { Locale.current.decimalSeparator ?? "." }

    private var openAccount: LedgerAccount? {
        let day = LedgerDates.calendar.startOfDay(for: date)
        return account.flatMap { document.accounts[$0] }.flatMap { $0.isOpen(on: day) ? $0 : nil }
    }

    private var accountValid: Bool {
        openAccount?.accepts(currency) == true
    }

    private var parsedAmount: (normalized: String, value: Decimal, places: Int)? {
        LedgerDraft.parseNormalizedDecimal(quantity, decimalSeparator: decimalSeparator)
    }

    private var parsedTolerance: Decimal? {
        let trimmed = tolerance.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return LedgerDraft.parseNormalizedDecimal(trimmed, decimalSeparator: decimalSeparator)?.value
    }

    private var toleranceValid: Bool {
        let trimmed = tolerance.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        return (parsedTolerance ?? -1) >= 0
    }

    private var canSave: Bool {
        accountValid && parsedAmount != nil && toleranceValid
    }

    private var currentLedgerBalance: Decimal? {
        guard let account, accountValid else { return nil }
        return LedgerDraft.ledgerBalance(for: account, currency: currency, before: date, in: document)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            formPanel
                            if !showingTolerance && tolerance.isEmpty {
                                addToleranceButton
                            }
                        }

                        if let actual = currentLedgerBalance {
                            comparisonPanel(actual: actual)
                        }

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

                        destination
                    }
                    .padding(LedgerStyle.margin)
                    .frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: focus) { old, field in
                    if old == .tolerance && field != .tolerance && tolerance.trimmingCharacters(in: .whitespaces).isEmpty {
                        showingTolerance = false
                    }
                    if showingCurrencyPicker && field != .currency && field != nil {
                        showingCurrencyPicker = false
                    }
                    if let field {
                        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(field, anchor: .top) }
                    }
                }
                .onChange(of: showingCurrencyPicker) { _, open in
                    if open {
                        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(Field.currency, anchor: .top) }
                    }
                }
                #if os(iOS)
                .safeAreaInset(edge: .bottom, spacing: 0) { keyboardBar }
                .task {
                    try? await Task.sleep(for: .milliseconds(350))
                    if !Task.isCancelled, focus == nil {
                        focus = accountValid ? .amount : .account
                    }
                }
                #else
                .defaultFocus($focus, accountValid ? .amount : .account)
                #endif
            }
            .scrollDismissesKeyboard(.never)
            .foregroundStyle(LedgerStyle.ink)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle("Balance Assertion")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    LedgerSaveToolbarButton(saving: saving, disabled: !canSave, action: submit)
                }
            }
            .disabled(saving)
        }
        .tint(LedgerStyle.accent)
        .interactiveDismissDisabled(saving)
    }

    private var formPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                fieldLabel("Date")
                Spacer(minLength: 0)
                DatePicker("Date", selection: $date, displayedComponents: .date)
                    .labelsHidden()
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)

            LedgerRule().padding(.leading, 12)

            accountSection

            LedgerRule().padding(.leading, 12)

            amountSection

            if showingTolerance || !tolerance.isEmpty {
                LedgerRule().padding(.leading, 12)
                toleranceRow
            }
        }
        .ledgerPanel(radius: 10)
    }

    @ViewBuilder private var accountSection: some View {
        let validAccount = openAccount != nil
        HStack(spacing: 10) {
            fieldLabel("Account")
            TextField("Assets:Checking", text: Binding(
                get: { accountQuery },
                set: { next in
                    accountQuery = next
                    let day = LedgerDates.calendar.startOfDay(for: date)
                    if let exact = document.accounts[next], exact.isOpen(on: day) {
                        selectAccount(exact.name)
                    } else {
                        account = nil
                    }
                }
            ))
            .font(.system(.subheadline, design: .monospaced))
            .focused($focus, equals: .account)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .submitLabel(.next)
            .onSubmit {
                if !validAccount, let first = suggestions.accountMatches(accountQuery, on: date).first {
                    selectAccount(first)
                }
                focus = .amount
            }
            if !accountQuery.isEmpty {
                Button {
                    accountQuery = ""
                    account = nil
                    focus = .account
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.faint)
                        .frame(width: 28, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
                .accessibilityLabel("Clear account")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .id(Field.account)

        if focus == .account, !validAccount {
            let matches = suggestions.accountMatches(accountQuery, on: date)
            if matches.isEmpty {
                Text(accountQuery.trimmingCharacters(in: .whitespaces).isEmpty
                     ? "No open accounts for this date"
                     : "No matching accounts for this date")
                    .font(.caption)
                    .foregroundStyle(LedgerStyle.muted)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(accountQuery.trimmingCharacters(in: .whitespaces).isEmpty ? "Suggested accounts" : "Matching accounts")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(LedgerStyle.faint)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                        .padding(.bottom, 4)
                    ForEach(matches.prefix(6), id: \.self) { match in
                        Button {
                            selectAccount(match)
                            focus = .amount
                        } label: {
                            HStack(spacing: 8) {
                                LedgerAccountPath(path: match)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(LedgerStyle.ink)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(LedgerPress())
                    }
                }
                .padding(.bottom, 4)
            }
        } else if let openAccount, !openAccount.accepts(currency) {
            Text("\(openAccount.name) does not allow \(currency).")
                .font(.caption)
                .foregroundStyle(LedgerStyle.clay)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
    }

    @ViewBuilder private var amountSection: some View {
        let restricted = account.flatMap { document.accounts[$0]?.currencies } ?? []
        let isLocked = restricted.count == 1

        HStack(spacing: 8) {
            fieldLabel("Balance")
            Button {
                negative.toggle()
            } label: {
                Text(verbatim: negative ? "−" : "+")
                    .font(.subheadline.weight(.semibold).monospaced())
                    .foregroundStyle(negative ? LedgerStyle.clay : LedgerStyle.positive)
                    .frame(width: 30, height: 26)
                    .background(negative ? LedgerStyle.peach : LedgerStyle.mint, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(LedgerPress())
            .accessibilityLabel(negative ? "Negative balance" : "Positive balance")
            .accessibilityHint("Switch sign")

            TextField("0.00", text: $quantity)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .focused($focus, equals: .amount)
                .ledgerDecimalInput()
                .accessibilityLabel("Balance amount")
                .submitLabel(.done)
                .onSubmit { focus = nil }
                .onChange(of: quantity) { _, new in
                    if let sign = new.first, ["-", "−", "+"].contains(sign) {
                        negative = sign != "+"
                        quantity = String(new.dropFirst())
                    }
                }

            Button {
                showingCurrencyPicker.toggle()
                focus = showingCurrencyPicker ? .currency : nil
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: currency)
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                    if !isLocked {
                        Image(systemName: showingCurrencyPicker ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(showingCurrencyPicker ? LedgerStyle.accent : LedgerStyle.faint)
                    }
                }
                .foregroundStyle(showingCurrencyPicker ? LedgerStyle.accent : LedgerStyle.ink)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(showingCurrencyPicker ? LedgerStyle.accentTint : LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle().inset(by: -4))
            }
            .buttonStyle(LedgerPress())
            .disabled(isLocked)
            .accessibilityLabel("Balance currency: \(currency)")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 42)
        .id(Field.amount)

        if showingCurrencyPicker {
            let accountDetails = account.flatMap { document.accounts[$0] }
            let choices = suggestions.currencyChoices(for: account, preferred: defaultCurrency, extra: [currency])
            let recent = suggestions.recentCurrencies(for: account)
            PostingCurrencyPicker(
                current: currency,
                accountLabel: account.map(LedgerAccountNames.short),
                choices: choices,
                recentForAccount: recent,
                siblingCurrencies: [],
                allowsCustom: accountDetails?.currencies.isEmpty ?? true,
                searchFocus: $focus,
                focusValue: .currency,
                select: { chosen in
                    currency = chosen
                    showingCurrencyPicker = false
                    focus = .amount
                },
                close: {
                    showingCurrencyPicker = false
                    if focus == .currency { focus = nil }
                }
            )
            .id(Field.currency)
        }
    }

    private var toleranceRow: some View {
        HStack(spacing: 8) {
            fieldLabel("Tolerance")
            Text(verbatim: "~")
                .font(.subheadline.weight(.medium).monospaced())
                .foregroundStyle(LedgerStyle.muted)
            TextField("0.01", text: $tolerance)
                .font(.subheadline.monospacedDigit())
                .focused($focus, equals: .tolerance)
                .ledgerDecimalInput()
                .accessibilityLabel("Tolerance amount")
                .submitLabel(.done)
                .onSubmit { focus = nil }
            Text(verbatim: currency)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(LedgerStyle.faint)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .id(Field.tolerance)
    }

    private var addToleranceButton: some View {
        Button {
            showingTolerance = true
            focus = .tolerance
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: "~")
                    .font(.caption.weight(.semibold))
                Text("Add tolerance")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(LedgerStyle.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle().inset(by: -6))
        }
        .buttonStyle(LedgerPress())
    }

    private func comparisonPanel(actual: Decimal) -> some View {
        let entered: Decimal? = parsedAmount.map { negative ? -$0.value : $0.value }
        let effectiveTolerance: Decimal = if let explicit = parsedTolerance, explicit >= 0 {
            explicit
        } else if let places = parsedAmount?.places, places > 0 {
            Decimal(sign: .plus, exponent: -places, significand: 1) * document.booking.toleranceMultiplier * 2
        } else {
            0
        }
        let difference = entered.map { $0 - actual }
        let matches = difference.map { abs($0) <= effectiveTolerance }

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Ledger balance")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(LedgerStyle.muted)
                LedgerAmountText(amount: .init(number: actual, currency: currency),
                                 showCode: true, signed: false,
                                 tint: LedgerStyle.ink, font: .subheadline.weight(.medium))
            }
            Spacer(minLength: 6)
            if let matches, let difference {
                if matches {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill").font(.caption2)
                        Text("Matches").font(.caption.weight(.medium))
                    }
                    .foregroundStyle(LedgerStyle.positive)
                } else {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("Off by")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(LedgerStyle.clay)
                        LedgerAmountText(amount: .init(number: difference, currency: currency),
                                         showCode: true, signed: true,
                                         tint: LedgerStyle.clay, font: .caption.weight(.semibold))
                    }
                }
            }
            if entered == nil || matches == false {
                Button {
                    applyLedgerBalance(actual)
                } label: {
                    Text("Use")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LedgerStyle.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(LedgerStyle.accentTint, in: Capsule())
                }
                .buttonStyle(LedgerPress())
                .accessibilityLabel("Use current ledger balance")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .ledgerPanel(radius: 10)
    }

    private func selectAccount(_ name: String) {
        account = name
        accountQuery = name
        let day = LedgerDates.calendar.startOfDay(for: date)
        let inferred = LedgerDraft.initialBalanceAccount(in: document, context: name, date: day)
        currency = inferred.currency
        let actual = LedgerDraft.ledgerBalance(for: name, currency: currency, before: date, in: document)
        if quantity.isEmpty {
            negative = actual < 0 || (actual == 0 && document.category(of: name)?.displaySign == -1)
        }
    }

    private func applyLedgerBalance(_ actual: Decimal) {
        negative = actual < 0
        let places = document.presentation.format.places[currency]
            ?? document.presentation.format.places["*"]
            ?? (LedgerFormat.isMoney(currency) ? 2 : nil)
        quantity = LedgerDraft.formatQuantity(abs(actual), places: places, decimalSeparator: decimalSeparator)
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(LedgerStyle.muted)
            .frame(width: 64, alignment: .leading)
    }

    private var destination: some View {
        HStack(spacing: 6) {
            Image(systemName: sample ? "book.closed" : "doc.text").accessibilityHidden(true)
            if document.files.count > 1 && !sample {
                Menu {
                    Picker("Save to", selection: $file) { ForEach(document.files, id: \.self) { Text(verbatim: $0).tag($0) } }
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: file)
                        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                    }
                }
                .accessibilityLabel("Save to \(file)")
            } else {
                Text(verbatim: sample ? "Sample ledger" : file)
            }
        }
        .font(.system(.caption2, design: .monospaced))
        .foregroundStyle(LedgerStyle.faint)
        .padding(.leading, 2)
    }

    #if os(iOS)
    @ViewBuilder private var keyboardBar: some View {
        if focus != nil {
            VStack(spacing: 0) {
                LedgerRule()
                HStack {
                    Spacer(minLength: 0)
                    Button("Done") { focus = nil }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LedgerStyle.accent)
                }
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 8)
                .background(LedgerStyle.surface)
            }
        }
    }
    #endif

    private func submit() {
        guard !saving, canSave,
              let text = LedgerDraft.formatBalanceAssertion(
                date: date,
                account: account,
                quantity: quantity,
                negative: negative,
                currency: currency,
                tolerance: showingTolerance ? tolerance : "",
                decimalSeparator: decimalSeparator
              ) else { return }
        saving = true
        error = nil
        Task {
            do {
                try await save(.appendBalance(path: file, text: text))
                dismiss()
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}
