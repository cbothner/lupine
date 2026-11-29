import Foundation

struct LedgerPresentationChecks {
    static func run() {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let older = day.addingTimeInterval(-86_400)
        let newer = day.addingTimeInterval(86_400)
        precondition(LedgerJournalAnchor.fallback(for: nil, surviving: [day]) == nil,
                     "An unpositioned journal must not jump to a day")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: [newer, day, older]) == nil,
                     "A surviving date must not be reset when entries or their source lines change")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: [newer, older]) == older,
                     "A deleted date falls back to the nearest day, preferring older on a tie")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: [newer, older.addingTimeInterval(-86_400)]) == newer,
                     "The nearest surviving day wins regardless of direction")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: []) == nil,
                     "An empty journal has no replacement target")
        print("Journal date anchor checks passed")
        accountQueries()
    }

    private static func accountQueries() {
        let document = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            option "name_assets" "Holdings"
            2025-01-01 open Holdings:Wallet
            2025-01-01 open Holdings:Wallet:Cash
            2025-01-01 open Holdings:WalletExtra
            2025-01-01 open Income:Work
            2025-01-01 open Expenses:Food
            2025-01-01 open Equity:Opening
            2025-01-01 price USD 2 CAD

            2025-01-15 * "Prior income"
              Holdings:Wallet  100 CAD
              Income:Work  -100 CAD
            2025-01-20 * "Prior expense"
              Expenses:Food  10 CAD
              Holdings:Wallet  -10 CAD
            2025-02-01 * "Parent posting"
              Holdings:Wallet  30 CAD
              Income:Work  -30 CAD
            2025-02-10 * "Signed split" #fixture
              Holdings:Wallet:Cash  -12 CAD
              Holdings:Wallet  -3 CAD
              Expenses:Food  15 CAD
              Holdings:Wallet:Cash  4 USD
              Equity:Opening  -4 USD
            2025-02-11 * "Prefix sibling only"
              Holdings:WalletExtra  700 CAD
              Income:Work  -700 CAD
            2025-02-28 * "Descendant posting"
              Holdings:Wallet:Cash  5 CAD
              Income:Work  -5 CAD
            2025-03-01 * "Future activity"
              Holdings:Wallet  820 CAD
              Income:Work  -900 CAD
              Expenses:Food  80 CAD
            """.utf8))
        precondition(document.notices.isEmpty, "Account query fixture must book without notices")
        let period = LedgerPeriod(start: LedgerDates.parse("2025-02-01"), end: LedgerDates.parse("2025-02-28")!)
        let path = "Holdings:Wallet"
        let scoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: path)
        guard let account = scoped.account(at: path) else { preconditionFailure("Exact parent lookup must succeed") }
        precondition(account.path == path && account.totals.values == ["CAD": 110, "USD": 4],
                     "Parent rolls up direct and descendant holdings, including prior but not future activity")
        precondition(account.children.map(\.path) == ["Holdings:Wallet:Cash"] &&
                     scoped.account(at: "Holdings:Wallet:Cash")?.totals.values == ["CAD": -7, "USD": 4],
                     "Descendant lookup uses the existing rolled-up tree")
        precondition(scoped.account(at: "Holdings:WalletExtra")?.totals.values == ["CAD": 700],
                     "A journal filter must not change report balances")
        precondition(scoped.account(at: "Holdings:WalletEx") == nil &&
                     scoped.account(at: "Holdings:Wallet:Missing") == nil && scoped.account(at: "Assets") == nil,
                     "Missing exact paths must not return a prefix sibling or a renamed root")
        precondition(scoped.account(at: "Holdings")?.totals.values == ["CAD": 810, "USD": 4] &&
                     scoped.account(at: "Income")?.path == "Income",
                     "Lookup supports both custom and default category roots")
        precondition(scoped.account(at: "Income:Work")?.totals.values == ["CAD": 735] &&
                     scoped.account(at: "Expenses:Food")?.totals.values == ["CAD": 15],
                     "Income and expense totals include only activity within the period")

        let scopedRows = scoped.journal.flatMap(\.rows)
        precondition(scopedRows.map { $0.transaction.narration } == ["Descendant posting", "Signed split", "Parent posting"],
                     "Scoped register includes parent and descendants, not a same-prefix sibling or out-of-period entries")
        let journal = LedgerReports.make(document: document, period: period, mode: .cost, filter: nil)
        precondition(journal.journal.flatMap(\.rows).map { $0.transaction.narration } ==
                     ["Descendant posting", "Prefix sibling only", "Signed split", "Parent posting"],
                     "Nil filter keeps the all-account Journal")

        let converted = LedgerReports.make(document: document, period: period, mode: .cad, filter: path)
        precondition(converted.account(at: path)?.totals.values == ["CAD": 118],
                     "Account lookup keeps the report's existing valuation")
        let convertedRows = converted.journal.flatMap(\.rows)
        precondition(scopedRows[1].summary == nil && convertedRows[1].summary == LedgerAmount(number: -7, currency: "CAD"),
                     "Mixed-currency cost has no single summary; conversion summarizes only matching postings")
        let original = document.transactions.first { $0.narration == "Signed split" }!
        for row in [scopedRows[1], convertedRows[1]] {
            let transaction = row.transaction
            precondition(transaction.postings.map(\.account) ==
                         ["Holdings:Wallet:Cash", path, "Expenses:Food", "Holdings:Wallet:Cash", "Equity:Opening"] &&
                         transaction.postings.compactMap(\.units) == [
                            .init(number: -12, currency: "CAD"), .init(number: -3, currency: "CAD"),
                            .init(number: 15, currency: "CAD"), .init(number: 4, currency: "USD"),
                            .init(number: -4, currency: "USD")
                         ], "Scoped rows retain every full account name and signed, multi-currency posting, including unmatched legs")
            precondition(transaction.id == original.id && transaction.date == original.date &&
                         transaction.flag == original.flag && transaction.payee == original.payee &&
                         transaction.narration == original.narration && transaction.tags == original.tags &&
                         transaction.source == original.source &&
                         transaction.postings.map(\.positions) == original.postings.map(\.positions),
                         "Journal rows retain the original transaction payload rather than projected postings")
        }
        print("Account query presentation checks passed")
    }
}
