import SwiftUI

struct ACBAccountsSheet: View {
    let apply: (Set<String>) -> Void
    private let choices: [String]
    @State private var selected: Set<String>
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    init(document: LedgerDocument, initial: Set<String>, apply: @escaping (Set<String>) -> Void) {
        choices = LedgerACB.accountChoices(in: document)
        _selected = State(initialValue: initial)
        self.apply = apply
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Taxable accounts") {
                    ForEach(choices.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { account in
                        let inherited = selected.contains { $0 != account && LedgerDocument.contains(account, in: $0) }
                        Button {
                            if selected.contains(account) { selected.remove(account) }
                            else {
                                selected = Set(selected.filter { !LedgerDocument.contains($0, in: account) })
                                selected.insert(account)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Text(verbatim: account).font(.footnote).foregroundStyle(LedgerStyle.ink)
                                Spacer(minLength: 0)
                                if selected.contains(account) || inherited {
                                    Image(systemName: "checkmark").foregroundStyle(inherited ? LedgerStyle.faint : LedgerStyle.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(inherited)
                        .accessibilityAddTraits(selected.contains(account) || inherited ? .isSelected : [])
                        .listRowBackground(LedgerStyle.surface)
                    }
                }
            }
            .searchable(text: $search, prompt: "Find an account")
            .scrollContentBackground(.hidden)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle("ACB Accounts")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(selected); dismiss() }.fontWeight(.semibold).disabled(selected.isEmpty)
                }
            }
        }
        .tint(LedgerStyle.accent)
    }
}
