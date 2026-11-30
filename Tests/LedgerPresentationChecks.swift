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
        precondition(scopedRows[0].summary == LedgerAmount(number: 5, currency: "CAD") &&
                     scopedRows[2].summary == LedgerAmount(number: 30, currency: "CAD") &&
                     scopedRows[1].summary == nil &&
                     scopedRows[1].scopedTotals?.values == ["CAD": -15, "USD": 4] &&
                     convertedRows[1].summary == LedgerAmount(number: -7, currency: "CAD"),
                     "Filtered rows carry exact signed leg totals; mixed-currency cost keeps summary nil with scopedTotals populated")

        let incomeScoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: "Income:Work")
        precondition(incomeScoped.journal.flatMap(\.rows).compactMap(\.summary) == [
            LedgerAmount(number: -5, currency: "CAD"),
            LedgerAmount(number: -700, currency: "CAD"),
            LedgerAmount(number: -30, currency: "CAD")
        ], "Income register rows carry negative leg totals matching the account sign")

        let expenseScoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: "Expenses:Food")
        precondition(expenseScoped.journal.flatMap(\.rows).compactMap(\.summary) == [
            LedgerAmount(number: 15, currency: "CAD")
        ], "Expense register rows carry only the expense leg total with positive sign")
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
        balanceAssertionRegisterChecks()
        transactionSummaries()
    }

    private static func balanceAssertionRegisterChecks() {
        let document = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            2025-01-01 open Assets:Wallet
            2025-01-01 open Assets:Wallet:Cash
            2025-01-01 open Assets:WalletExtra
            2025-01-01 open Assets:Savings
            2025-01-01 open Income:Work
            2025-01-01 open Equity:Opening
            2025-01-01 price USD 2 CAD

            2025-01-15 * "Initial deposit"
              Assets:Wallet  100.00 CAD
              Income:Work  -100.00 CAD

            2025-01-15 * "USD deposit"
              Assets:Wallet:Cash  10.00 USD
              Equity:Opening  -10.00 USD

            2025-01-20 balance Assets:Wallet:Cash 10.00 USD

            2025-02-01 balance Assets:Wallet 100.00 CAD
            2025-02-01 balance Assets:Wallet:Cash 10.00 ~ 0.05 USD
            2025-02-01 balance Assets:WalletExtra 0.00 CAD
            2025-02-01 * "Same-day spending"
              Assets:Wallet  -25.00 CAD
              Equity:Opening  25.00 CAD

            2025-02-10 balance Assets:Savings 500.00 CAD
            2025-03-05 balance Assets:Wallet 75.00 CAD
            """.utf8))
        precondition(document.notices.count == 1 && document.balanceAssertions.count == 6,
                     "Document records all balance assertions including failures")
        let failed = document.balanceAssertions.first { $0.account == "Assets:Savings" }
        precondition(failed?.passed == false && failed?.actual == 0 && failed?.amount == LedgerAmount(number: 500, currency: "CAD"),
                     "Failed balance assertion records mismatch and actual balance")

        let period = LedgerPeriod(start: LedgerDates.parse("2025-02-01"), end: LedgerDates.parse("2025-02-28")!)
        let journal = LedgerReports.make(document: document, period: period, mode: .cad, filter: nil)
        precondition(journal.journal.map(\.date) == [
            LedgerDates.parse("2025-02-10")!,
            LedgerDates.parse("2025-02-01")!
        ], "Journal includes assertion-only days and mixed days in reverse-chronological order")
        precondition(journal.journal[0].rows.isEmpty && journal.journal[0].assertions.map(\.account) == ["Assets:Savings"],
                     "Assertion-only day renders assertions with empty transaction rows")
        precondition(journal.journal[1].rows.map { $0.transaction.narration } == ["Same-day spending"],
                     "Mixed day retains transactions above start-of-day assertions")
        precondition(journal.journal[1].assertions.map(\.account) == [
            "Assets:Wallet", "Assets:Wallet:Cash", "Assets:WalletExtra"
        ], "Same-day adjacent balance assertions preserve source order")
        precondition(journal.journal[1].assertions[1].amount == LedgerAmount(number: 10, currency: "USD") &&
                     journal.journal[1].assertions[1].tolerance == Decimal(string: "0.05"),
                     "Converted report keeps balance assertions in their exact asserted currency and tolerance")

        let scoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: "Assets:Wallet")
        precondition(scoped.journal.map(\.date) == [LedgerDates.parse("2025-02-01")!],
                     "Scoped register excludes unrelated accounts and out-of-period assertions")
        precondition(scoped.journal[0].assertions.map(\.account) == ["Assets:Wallet", "Assets:Wallet:Cash"],
                     "Scoped register includes parent and descendant assertions, excluding prefix siblings")

        // Unbounded journal includes all transactions and assertions across all dates.
        let unboundedJournal = LedgerReports.journal(document: document)
        precondition(unboundedJournal.map(\.date) == [
            LedgerDates.parse("2025-03-05")!,
            LedgerDates.parse("2025-02-10")!,
            LedgerDates.parse("2025-02-01")!,
            LedgerDates.parse("2025-01-20")!,
            LedgerDates.parse("2025-01-15")!
        ], "Unbounded journal includes all historical and latest transactions and assertions")

        // Unbounded balance account query (start: nil) with includeChart: false matches balance as of end
        // while including all prior activity and assertions back to the account's beginning.
        let unboundedWallet = LedgerReports.make(
            document: document,
            period: LedgerPeriod(start: nil, end: LedgerDates.parse("2025-02-28")!),
            mode: .cost,
            filter: "Assets:Wallet",
            includeChart: false
        )
        precondition(unboundedWallet.points.isEmpty &&
                     unboundedWallet.account(at: "Assets:Wallet")?.totals.values == scoped.account(at: "Assets:Wallet")?.totals.values,
                     "Chartless unbounded balance account report matches exact account balance as of end")
        precondition(unboundedWallet.journal.map(\.date) == [
            LedgerDates.parse("2025-02-01")!,
            LedgerDates.parse("2025-01-20")!,
            LedgerDates.parse("2025-01-15")!
        ], "Unbounded balance account register scrolls back through all prior activity and assertions")
        print("Balance assertion register checks passed")
    }

    private static func transactionSummaries() {
        let document = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            2025-01-01 open Assets:Chequing
            2025-01-01 open Assets:Broker
            2025-01-01 open Liabilities:Card
            2025-01-01 open Expenses:Food:Restaurants
            2025-01-01 open Expenses:Taxes
            2025-01-01 open Income:Salary
            2025-01-01 open Income:CapitalGains

            2025-01-02 * "Lejeune et Freres" "Dinner"
              Liabilities:Card  -68.40 CAD
              Expenses:Food:Restaurants  68.40 CAD

            2025-01-03 * "Employer" "Payroll"
              Assets:Chequing  3200.00 CAD
              Expenses:Taxes  800.00 CAD
              Income:Salary  -4000.00 CAD

            2025-01-04 * "Buy ZGLD"
              Assets:Broker  10 ZGLD {50.00 CAD}
              Assets:Chequing  -500.00 CAD

            2025-01-05 * "Sell ZGLD"
              Assets:Broker  -10 ZGLD {} @ 55.00 CAD
              Assets:Broker  550.00 CAD
              Income:CapitalGains  -50.00 CAD
            """.utf8))
        precondition(document.notices.isEmpty, "Summary fixture must book cleanly")

        let dinner = LedgerTransactionSummary.make(for: document.transactions[0], preferredCurrency: "CAD")
        precondition(dinner.magnitude == LedgerAmount(number: Decimal(string: "68.40")!, currency: "CAD"),
                     "Two-leg magnitude equals transaction debit total")
        precondition(dinner.legs == [
            .init(account: "Expenses:Food:Restaurants", directions: [.up]),
            .init(account: "Liabilities:Card", directions: [.down])
        ], "Debits (↑) appear before credits (↓) regardless of source order")

        let payroll = LedgerTransactionSummary.make(for: document.transactions[1], preferredCurrency: "CAD")
        precondition(payroll.magnitude == LedgerAmount(number: 4000, currency: "CAD"),
                     "Split transaction magnitude equals total debit volume")
        precondition(payroll.legs == [
            .init(account: "Assets:Chequing", directions: [.up]),
            .init(account: "Expenses:Taxes", directions: [.up]),
            .init(account: "Income:Salary", directions: [.down])
        ], "Multi-leg splits preserve all directional legs")

        let sell = LedgerTransactionSummary.make(for: document.transactions[3], preferredCurrency: "CAD")
        precondition(sell.magnitude == LedgerAmount(number: 550, currency: "CAD"),
                     "Lot reduction uses booked weights for single CAD magnitude")
        precondition(sell.legs == [
            .init(account: "Assets:Broker", directions: [.up, .down]),
            .init(account: "Income:CapitalGains", directions: [.down])
        ], "Same-account multi-currency legs dedupe the account name and keep exact arrows")
        precondition(sell.legs[0].arrows == "↑↓", "Deduped leg formats both arrows compactly")
        print("Transaction summary presentation checks passed")
        chartScales()
    }

    private static func chartScales() {
        let incomeScale = StatementChartScale.make(values: [-45_000, 0, 102_000], balance: false)
        precondition(incomeScale.domain.lowerBound > -60_000 && incomeScale.domain.upperBound < 120_000,
                     "Income scale should stay tight around data instead of expanding to -100K...200K")
        precondition(incomeScale.ticks == [-50_000, 0, 50_000, 100_000],
                     "Income scale should pick clean 50K ticks including zero")

        let balanceScale = StatementChartScale.make(values: [1_600_000, 1_750_000, 1_890_000], balance: true)
        precondition(balanceScale.domain.lowerBound > 1_550_000 && balanceScale.domain.upperBound < 1_940_000,
                     "Balance scale should fill vertical space tightly")
        precondition(balanceScale.ticks == [1_600_000, 1_700_000, 1_800_000, 1_900_000],
                     "Balance scale should pick clean 100K interior ticks")

        let zeroBasedBalance = StatementChartScale.make(values: [0, 38_000, 78_952], balance: true)
        precondition(zeroBasedBalance.domain.lowerBound == 0,
                     "Non-negative balance series must not waste space below zero")
        precondition(zeroBasedBalance.ticks == [0, 25_000, 50_000, 75_000],
                     "Non-negative balance series should use clean 25K ticks")

        let months11 = LedgerChartCadence.monthly.bucketEnds(from: LedgerDates.parse("2026-01-01")!,
                                                             through: LedgerDates.parse("2026-11-28")!)
        let yearTicks = StatementChartXAxis.make(dates: months11, cadence: .monthly)
        precondition(yearTicks.count == 11 && yearTicks.first?.label == "Jan" && yearTicks.last?.label == "Nov",
                     "Single-year monthly chart labels every month cleanly")

        let multiYear = LedgerChartCadence.monthly.bucketEnds(from: LedgerDates.parse("2021-01-01")!,
                                                              through: LedgerDates.parse("2026-11-28")!)
        let multiYearTicks = StatementChartXAxis.make(dates: multiYear, cadence: .monthly)
        precondition(multiYearTicks.map(\.label) == ["2021", "2022", "2023", "2024", "2025", "2026"],
                     "Multi-year monthly chart labels each year")

        let days28 = LedgerChartCadence.daily.bucketEnds(from: LedgerDates.parse("2026-11-01")!,
                                                         through: LedgerDates.parse("2026-11-28")!)
        let dayTicks = StatementChartXAxis.make(dates: days28, cadence: .daily)
        precondition(dayTicks.map(\.label) == ["Nov 1", "5", "10", "15", "20", "25"],
                     "Single-month daily chart shows month start plus 5-day milestones")

        let days90 = LedgerChartCadence.daily.bucketEnds(from: LedgerDates.parse("2026-08-28")!,
                                                         through: LedgerDates.parse("2026-11-28")!)
        let quarterTicks = StatementChartXAxis.make(dates: days90, cadence: .daily)
        precondition(quarterTicks.map(\.label) == ["Sep", "15", "Oct", "15", "Nov", "15"],
                     "Three-month daily chart labels month boundaries and mid-month ticks")
        print("Chart scale checks passed")
    }
}
