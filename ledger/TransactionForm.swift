import SwiftUI

struct TransactionForm: View {
    private enum Field: Hashable { case amount(UUID), annotation(UUID), payee, memo }

    let document: LedgerDocument
    let sample: Bool
    let save: (LedgerFiles.Change) async throws -> Void
    private let currencies: [String]
    private let defaultCurrency: String

    @State private var date = LedgerDates.calendar.startOfDay(for: .now)
    @State private var postings: [LedgerDraftPosting]
    @State private var expandedAnnotations: Set<UUID> = []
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
        let today = LedgerDates.calendar.startOfDay(for: .now)
        let selected = account.flatMap { document.accounts[$0] }.flatMap { Self.isOpen($0, on: today) ? $0 : nil }
        let currency = selected?.currencies.first ?? document.operatingCurrencies.first ?? "CAD"
        defaultCurrency = currency
        _file = State(initialValue: document.root)
        var codes = Set(document.operatingCurrencies + ["CAD", "USD", currency])
        for account in document.accounts.values { codes.formUnion(account.currencies) }
        for tx in document.transactions {
            for post in tx.postings { if let code = post.units?.currency { codes.insert(code) } }
        }
        currencies = [currency] + codes.subtracting([currency]).sorted()
        let compatible = Set(document.accounts.values.filter { Self.isOpen($0, on: today) && Self.accepts($0, currency) }.map(\.name))
        let expense = document.transactions.reversed().lazy.flatMap(\.postings).first { post in
            post.units?.currency == currency && post.account.hasPrefix(document.root(for: .expenses) + ":") && compatible.contains(post.account)
        }?.account
        let cash = compatible.filter { name in
            name.hasPrefix(document.root(for: .assets) + ":") && name != selected?.name
        }.sorted()
        let bank = cash.first { name in
            let lower = name.lowercased()
            return ["checking", "chequing", "cash"].contains { lower.contains($0) }
        }
        let first = selected?.name ?? expense
        let negative = selected.map { document.category(of: $0.name)?.displaySign == -1 } ?? false
        _postings = State(initialValue: [.init(account: first, currency: currency, negative: negative),
                                        .init(account: bank, currency: currency, negative: !negative)])
    }

    private var decimalSeparator: String { Locale.current.decimalSeparator ?? "." }

    private var accounts: [LedgerAccount] {
        let day = LedgerDates.calendar.startOfDay(for: date)
        return document.accounts.values.filter { Self.isOpen($0, on: day) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var accountsValid: Bool {
        let day = LedgerDates.calendar.startOfDay(for: date)
        return postings.allSatisfy { posting in
            guard let name = posting.account, let account = document.accounts[name] else { return false }
            return Self.isOpen(account, on: day) && Self.accepts(account, posting.currency)
        }
    }

    var body: some View {
        let status = LedgerDraft.status(postings, decimalSeparator: decimalSeparator)
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        header
                        VStack(spacing: 0) {
                            ForEach($postings) { $posting in
                                if posting.id != postings.first?.id { LedgerRule().padding(.horizontal, 12) }
                                postingRow($posting).id(posting.id)
                            }
                            LedgerRule().padding(.horizontal, 12)
                            Button {
                                let added = LedgerDraftPosting(currency: postings.last?.currency ?? defaultCurrency)
                                postings.append(added)
                                focus = nil
                            } label: {
                                Label("Add posting", systemImage: "plus.circle")
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(LedgerStyle.accent)
                                    .frame(maxWidth: .infinity, minHeight: 43, alignment: .leading)
                                    .padding(.horizontal, 12).contentShape(Rectangle())
                            }
                            .buttonStyle(LedgerPress())
                        }
                        .ledgerPanel()
                        balanceStrip(status)
                        if let error {
                            Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(LedgerStyle.clay)
                        }
                        destination
                    }
                    .padding(LedgerStyle.margin).frame(maxWidth: 620).frame(maxWidth: .infinity)
                }
                .onChange(of: postings.count) { old, new in
                    if new > old, let id = postings.last?.id { withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .foregroundStyle(LedgerStyle.ink)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle("New Transaction")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() }
                    else { Button("Save", action: submit).fontWeight(.semibold).disabled(!status.canSave || !accountsValid) }
                }
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { focus = nil } }
                #endif
            }
            .disabled(saving)
        }
        .tint(LedgerStyle.accent)
        .interactiveDismissDisabled(saving)
    }

    private var header: some View {
        VStack(spacing: 0) {
            DatePicker("Date", selection: $date, displayedComponents: .date)
                .padding(.horizontal, 12).frame(minHeight: 43)
            LedgerRule().padding(.horizontal, 12)
            TextField("Payee", text: $payee).focused($focus, equals: .payee)
                .submitLabel(.next).onSubmit { focus = .memo }
                .padding(.horizontal, 12).frame(minHeight: 42)
            LedgerRule().padding(.horizontal, 12)
            TextField("Memo", text: $memo).focused($focus, equals: .memo)
                .submitLabel(.done).onSubmit { focus = nil }
                .padding(.horizontal, 12).frame(minHeight: 42)
        }
        .font(.subheadline).ledgerPanel()
    }

    private func postingRow(_ posting: Binding<LedgerDraftPosting>) -> some View {
        let id = posting.wrappedValue.id
        let account = posting.wrappedValue.account
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                NavigationLink {
                    AccountPicker(accounts: accounts, choice: Binding(get: { posting.wrappedValue.account }, set: { name in
                        posting.account.wrappedValue = name
                        if let name, let eligible = document.accounts[name]?.currencies, !eligible.isEmpty,
                           !eligible.contains(posting.currency.wrappedValue) {
                            posting.currency.wrappedValue = eligible.first!
                        }
                    }))
                } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: account ?? "Choose account")
                            .font(.footnote.weight(.medium)).foregroundStyle(account == nil ? LedgerStyle.accent : LedgerStyle.ink)
                            .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(LedgerStyle.faint)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 35).contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
                Menu {
                    if expandedAnnotations.contains(id) {
                        Button("Remove Price or Cost", role: .destructive) {
                            expandedAnnotations.remove(id)
                            posting.annotation.wrappedValue = ""
                        }
                    } else {
                        Button("Add Price or Cost…") { expandedAnnotations.insert(id) }
                    }
                    if postings.count > 2 {
                        Button("Remove Posting", role: .destructive) { postings.removeAll { $0.id == id }; expandedAnnotations.remove(id) }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.footnote.weight(.semibold)).foregroundStyle(LedgerStyle.muted)
                        .frame(width: 33, height: 35).contentShape(Rectangle())
                }
                .accessibilityLabel("Posting options")
            }
            HStack(spacing: 6) {
                Button {
                    posting.negative.wrappedValue.toggle()
                } label: {
                    let negative = posting.negative.wrappedValue
                    Image(systemName: negative ? "minus" : "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(negative ? LedgerStyle.clay : LedgerStyle.accent)
                        .frame(width: 31, height: 31)
                        .background(negative ? LedgerStyle.peach : LedgerStyle.mint, in: RoundedRectangle(cornerRadius: 7))
                        .frame(width: 41, height: 36).contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
                .accessibilityLabel(posting.negative.wrappedValue ? "Negative amount" : "Positive amount")
                .accessibilityHint("Switch sign")
                TextField("0.00", text: posting.quantity)
                    .font(.subheadline.monospacedDigit()).focused($focus, equals: .amount(id))
                    .ledgerDecimalInput().accessibilityLabel("Posting amount")
                    .onChange(of: posting.quantity.wrappedValue) { _, new in
                        if let sign = new.first, ["-", "−", "+"].contains(sign) {
                            posting.negative.wrappedValue = sign != "+"
                            posting.quantity.wrappedValue = String(new.dropFirst())
                        }
                    }
                currencyPicker(posting.currency, for: account)
            }
            .padding(.horizontal, 4)
            .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 9))
            if expandedAnnotations.contains(id) {
                TextField("@ price or {cost}", text: posting.annotation)
                    .font(.footnote.monospaced()).focused($focus, equals: .annotation(id))
                    .ledgerCodeInput().accessibilityLabel("Beancount price or lot cost")
                    .frame(minHeight: 33)
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 9).padding(.top, 2)
    }

    private func currencyPicker(_ selection: Binding<String>, for account: String?) -> some View {
        let restricted = account.flatMap { document.accounts[$0]?.currencies } ?? []
        let choices = restricted.isEmpty ? currencies : restricted
        return Menu {
            Picker("Currency", selection: selection) {
                ForEach(choices, id: \.self) { Text(verbatim: $0).tag($0) }
            }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: selection.wrappedValue).font(.footnote.monospaced().weight(.medium))
                if choices.count > 1 { Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)) }
            }
            .foregroundStyle(LedgerStyle.ink).padding(.horizontal, 8).frame(minHeight: 37)
        }
        .disabled(choices.count <= 1)
        .accessibilityLabel("Posting currency: \(selection.wrappedValue)")
    }

    @ViewBuilder private func balanceStrip(_ status: LedgerDraft.Status) -> some View {
        switch status {
        case .incomplete:
            if let fill = LedgerDraft.fill(postings, decimalSeparator: decimalSeparator), let row = postings.first(where: { $0.id == fill.id }) {
                Button {
                    guard let index = postings.firstIndex(where: { $0.id == fill.id }) else { return }
                    postings[index].negative = fill.amount < 0
                    postings[index].quantity = abs(fill.amount).description.replacingOccurrences(of: ".", with: decimalSeparator)
                    focus = nil
                } label: {
                    HStack {
                        Label("Fill remainder", systemImage: "equal.circle").font(.footnote.weight(.semibold))
                        Spacer()
                        LedgerAmountText(amount: .init(number: fill.amount, currency: row.currency), signed: true, tint: LedgerStyle.accent)
                    }
                    .foregroundStyle(LedgerStyle.accent).padding(.horizontal, 10).frame(minHeight: 40)
                    .background(LedgerStyle.mint, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
            }
        case .invalid:
            statusLabel("Check posting amount or annotation", icon: "exclamationmark.circle", tint: LedgerStyle.clay)
        case .balanced, .needsBooking:
            if !accountsValid {
                statusLabel("Check account, date, or currency", icon: "exclamationmark.circle", tint: LedgerStyle.clay)
            } else if status == .balanced {
                statusLabel("Balanced", icon: "checkmark.circle", tint: LedgerStyle.accent)
            } else {
                statusLabel("Lots checked on save", icon: "equal.circle", tint: LedgerStyle.muted)
            }
        case .unbalanced(let totals):
            HStack(alignment: .top, spacing: 8) {
                statusLabel("Unbalanced", icon: "exclamationmark.circle", tint: LedgerStyle.clay)
                Spacer(minLength: 0)
                LedgerAmounts(totals: totals, preferred: defaultCurrency, showCode: true, signed: true)
            }
        }
    }

    private func statusLabel(_ title: String, icon: String, tint: Color) -> some View {
        Label(title, systemImage: icon).font(.footnote.weight(.medium)).foregroundStyle(tint)
    }

    private var destination: some View {
        HStack(spacing: 6) {
            Image(systemName: sample ? "book.closed" : "doc.text").accessibilityHidden(true)
            if document.files.count > 1 && !sample {
                Menu {
                    Picker("Save to", selection: $file) { ForEach(document.files, id: \.self) { Text(verbatim: $0).tag($0) } }
                } label: {
                    HStack(spacing: 5) { Text(verbatim: file); Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)) }
                }
                .accessibilityLabel("Save to \(file)")
            } else { Text(sample ? "Sample ledger" : file) }
        }
        .font(.caption2.monospaced()).foregroundStyle(LedgerStyle.muted)
        .padding(.leading, 2)
    }

    private static func accepts(_ account: LedgerAccount, _ currency: String) -> Bool {
        account.currencies.isEmpty || account.currencies.contains(currency)
    }

    private static func isOpen(_ account: LedgerAccount, on day: Date) -> Bool {
        (account.opened ?? .distantPast) <= day && day < (account.closed ?? .distantFuture)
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

private struct AccountPicker: View {
    let accounts: [LedgerAccount]
    @Binding var choice: String?
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let filtered = accounts.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || LedgerAccountNames.breadcrumb($0.name).localizedCaseInsensitiveContains(search) }
        List(filtered, id: \.name) { account in
            Button {
                choice = account.name
                dismiss()
            } label: {
                HStack {
                    Text(verbatim: account.name).font(.footnote).foregroundStyle(LedgerStyle.ink)
                    Spacer()
                    if account.name == choice { Image(systemName: "checkmark").foregroundStyle(LedgerStyle.accent) }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(LedgerStyle.surface)
        }
        .scrollContentBackground(.hidden)
        .background(LedgerStyle.background)
        .overlay { if filtered.isEmpty { ContentUnavailableView("No accounts", systemImage: "magnifyingglass") } }
        .searchable(text: $search, prompt: "Find an account")
        .ledgerNavigationTitle("Account")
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
