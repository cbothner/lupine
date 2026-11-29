import SwiftUI

struct TransactionForm: View {
    private enum Field: Hashable { case payee, memo, account(UUID), amount(UUID), annotation(UUID) }

    let document: LedgerDocument
    let sample: Bool
    let save: (LedgerFiles.Change) async throws -> Void
    private let currencies: [String]
    private let defaultCurrency: String
    private let suggestions: LedgerEntrySuggestions

    @State private var date = LedgerDates.calendar.startOfDay(for: .now)
    @State private var postings: [LedgerDraftPosting]
    @State private var expandedAnnotations: Set<UUID> = []
    @State private var accountQueries: [UUID: String] = [:]
    @State private var payee = ""
    @State private var memo = ""
    @State private var file: String
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?

    init(document: LedgerDocument, sample: Bool, account: String?, save: @escaping (LedgerFiles.Change) async throws -> Void) {
        self.document = document
        self.sample = sample
        self.save = save
        let initial = LedgerDraft.initialPostings(in: document, context: account, date: .now)
        let currency = initial[0].currency
        defaultCurrency = currency
        _postings = State(initialValue: initial)
        _file = State(initialValue: document.root)
        suggestions = LedgerEntrySuggestions(document: document)
        var codes = Set(document.operatingCurrencies + ["CAD", "USD", currency])
        for account in document.accounts.values { codes.formUnion(account.currencies) }
        for tx in document.transactions {
            for post in tx.postings { if let code = post.units?.currency { codes.insert(code) } }
        }
        currencies = [currency] + codes.subtracting([currency]).sorted()
    }

    private var decimalSeparator: String { Locale.current.decimalSeparator ?? "." }

    private func openAccount(_ name: String?) -> LedgerAccount? {
        let day = LedgerDates.calendar.startOfDay(for: date)
        return name.flatMap { document.accounts[$0] }.flatMap { $0.isOpen(on: day) ? $0 : nil }
    }

    private var accountsValid: Bool {
        postings.allSatisfy { openAccount($0.account)?.accepts($0.currency) == true }
    }

    var body: some View {
        let status = LedgerDraft.status(postings, decimalSeparator: decimalSeparator)
        let fill = accountsValid ? LedgerDraft.fill(postings, decimalSeparator: decimalSeparator) : nil
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerSection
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
                        destination
                    }
                    .padding(LedgerStyle.margin)
                    .frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: focus) { _, field in
                    if let field, field != .payee {
                        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(field, anchor: .top) }
                    }
                }
                #if os(iOS)
                .safeAreaInset(edge: .bottom, spacing: 0) { keyboardBar }
                .task {
                    // The sheet's text fields can't become first responder during presentation.
                    try? await Task.sleep(for: .milliseconds(350))
                    if !Task.isCancelled, focus == nil { focus = .payee }
                }
                #else
                .defaultFocus($focus, .payee)
                #endif
            }
            .scrollDismissesKeyboard(.never)
            .foregroundStyle(LedgerStyle.ink)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle("New Transaction")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() }
                    else { Button("Save", action: submit).fontWeight(.semibold).disabled(!status.canSave || !accountsValid) }
                }
            }
            .disabled(saving)
        }
        .tint(LedgerStyle.accent)
        .interactiveDismissDisabled(saving)
    }

    private var headerSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                fieldLabel("Date")
                Spacer(minLength: 0)
                DatePicker("Date", selection: $date, displayedComponents: .date)
                    .labelsHidden()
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
                    Button { payee = "" } label: {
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
        }
        .ledgerPanel(radius: 10)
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
                    postingRow(postingBinding(for: posting), remainder: fill?.id == posting.id ? fill?.amount : nil)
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

    private func postingRow(_ posting: Binding<LedgerDraftPosting>, remainder: Decimal?) -> some View {
        let id = posting.wrappedValue.id
        let account = posting.wrappedValue.account
        let validAccount = openAccount(account) != nil
        let negative = posting.wrappedValue.negative

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(verbatim: negative ? "↓" : "↑")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(negative ? LedgerStyle.clay : LedgerStyle.positive)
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

                TextField("0.00", text: posting.quantity)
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

                currencyPicker(posting.currency, for: account)
            }
            .padding(.leading, 30)
            .padding(.trailing, 12)
            .padding(.bottom, remainder != nil || expandedAnnotations.contains(id) ? 6 : 9)
            .padding(.top, 2)
            .id(Field.amount(id))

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
        postings[index].account = name
        if !account.accepts(postings[index].currency), let currency = account.currencies.first {
            postings[index].currency = currency
        }
        accountQueries[id] = nil
        focus = .amount(id)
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
        if focus == .account(id) || focus == .amount(id) || focus == .annotation(id) { focus = nil }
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

    private func currencyPicker(_ selection: Binding<String>, for account: String?) -> some View {
        let restricted = account.flatMap { document.accounts[$0]?.currencies } ?? []
        let choices = restricted.isEmpty ? currencies : restricted
        return Menu {
            Picker("Currency", selection: selection) {
                ForEach(choices, id: \.self) { Text(verbatim: $0).tag($0) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: selection.wrappedValue)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                if choices.count > 1 {
                    Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(LedgerStyle.faint)
                }
            }
            .foregroundStyle(LedgerStyle.ink)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle().inset(by: -4))
        }
        .disabled(choices.count <= 1)
        .accessibilityLabel("Posting currency: \(selection.wrappedValue)")
    }

    @ViewBuilder private func balanceBadge(_ status: LedgerDraft.Status) -> some View {
        switch status {
        case .incomplete:
            EmptyView()
        case .invalid:
            badgeLabel("Check amount", icon: "exclamationmark.circle", tint: LedgerStyle.clay)
        case .balanced, .needsBooking:
            if !accountsValid {
                badgeLabel("Check accounts", icon: "exclamationmark.circle", tint: LedgerStyle.clay)
            } else if status == .balanced {
                badgeLabel("Balanced", icon: "checkmark", tint: LedgerStyle.positive)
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

    private func submit() {
        guard accountsValid, LedgerDraft.status(postings, decimalSeparator: decimalSeparator).canSave else { return }
        let lines = postings.compactMap { $0.line(decimalSeparator: decimalSeparator) }
        guard lines.count == postings.count else { return }
        let party = payee.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = party.isEmpty ? Beancount.quote(notes) : Beancount.quote(party) + " " + Beancount.quote(notes)
        let text = (["\(LedgerDates.iso(date)) * \(heading)"] + lines).joined(separator: "\n")
        focus = nil
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do { try await save(.append(path: file, text: text)); dismiss() }
            catch { self.error = error.localizedDescription }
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
