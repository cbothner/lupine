import Foundation

struct PresentationChecks {
    static func run() throws {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let older = day.addingTimeInterval(-86_400)
        let newer = day.addingTimeInterval(86_400)
        try check(LedgerJournalAnchor.fallback(for: nil, surviving: [day]) == nil,
                  "An unpositioned journal must not jump to a day")
        try check(LedgerJournalAnchor.fallback(for: day, surviving: [newer, day, older]) == nil,
                  "A surviving date must not be reset when entries or their source lines change")
        try check(LedgerJournalAnchor.fallback(for: day, surviving: [newer, older]) == older,
                  "A deleted date falls back to the nearest day, preferring older on a tie")
        try check(LedgerJournalAnchor.fallback(for: day, surviving: [newer, older.addingTimeInterval(-86_400)]) == newer,
                  "The nearest surviving day wins regardless of direction")
        try check(LedgerJournalAnchor.fallback(for: day, surviving: []) == nil,
                  "An empty journal has no replacement target")
        let d1 = LedgerDates.parse("2025-02-01")!
        let d2 = LedgerDates.parse("2025-02-03")!
        let d3 = LedgerDates.parse("2025-02-07")!
        let journalDates = [d3, d2, d1]
        try check(LedgerJournalAnchor.target(for: d2, in: journalDates) == d2,
                  "Jump target returns an exact matching journal day")
        try check(LedgerJournalAnchor.target(for: d2.addingTimeInterval(3600 * 14), in: journalDates) == d2,
                  "Jump target normalizes non-midnight times to the start of the day")
        try check(LedgerJournalAnchor.target(for: LedgerDates.parse("2025-02-02")!, in: journalDates) == d1,
                  "Jump target prefers the older day on an equal-distance tie")
        try check(LedgerJournalAnchor.target(for: LedgerDates.parse("2025-02-06")!, in: journalDates) == d3,
                  "Jump target selects the nearest day regardless of direction")
        try check(LedgerJournalAnchor.target(for: LedgerDates.parse("2024-12-01")!, in: journalDates) == d1 &&
                  LedgerJournalAnchor.target(for: LedgerDates.parse("2026-01-01")!, in: journalDates) == d3,
                  "Out-of-range jump targets clamp to the oldest or newest journal day")
        try check(LedgerJournalAnchor.target(for: d2, in: []) == nil,
                  "Jump target returns nil for an empty journal")
        try check(LedgerJournalAnchor.targetOnOrBefore(for: d2, in: journalDates) == d2,
                  "Range-end target returns an exact matching journal day")
        try check(LedgerJournalAnchor.targetOnOrBefore(for: d2.addingTimeInterval(3600 * 14), in: journalDates) == d2,
                  "Range-end target normalizes non-midnight times to the start of the day")
        try check(LedgerJournalAnchor.targetOnOrBefore(for: LedgerDates.parse("2025-02-06")!, in: journalDates) == d2,
                  "Range-end target picks the latest day on or before the end even when a future day is closer")
        try check(LedgerJournalAnchor.targetOnOrBefore(for: LedgerDates.parse("2024-12-01")!, in: journalDates) == d1,
                  "Range-end target falls back to the oldest day when all entries are later")
        try check(LedgerJournalAnchor.targetOnOrBefore(for: LedgerDates.parse("2026-01-01")!, in: journalDates) == d3,
                  "Range-end target returns the newest day when the range end is past the journal")
        try check(LedgerJournalAnchor.targetOnOrBefore(for: d2, in: []) == nil,
                  "Range-end target returns nil for an empty journal")
        try accountQueries()
        try balanceAssertionRegisterChecks()
        try transactionSummaries()
        try chartScales()
        try chartRanges()
        try multiCurrencyPresentation()
        try accountTableCollapsing()
        try registerJumpTargets()
    }

    static func check(_ value: @autoclosure () -> Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) throws {
        guard value() else { throw LedgerFileError("Presentation check failed (\(file):\(line)): \(message)") }
    }

    private static func accountQueries() throws {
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
        try check(document.notices.isEmpty, "Account query fixture must book without notices")
        let period = LedgerPeriod(start: LedgerDates.parse("2025-02-01"), end: LedgerDates.parse("2025-02-28")!)
        let path = "Holdings:Wallet"
        let scoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: path)
        let account = try LupineChecks.require(scoped.account(at: path), "Exact parent lookup must succeed")
        try check(account.path == path && account.totals.values == ["CAD": 110, "USD": 4],
                  "Parent rolls up direct and descendant holdings, including prior but not future activity")
        try check(account.children.map(\.path) == ["Holdings:Wallet:Cash"] &&
                  scoped.account(at: "Holdings:Wallet:Cash")?.totals.values == ["CAD": -7, "USD": 4],
                  "Descendant lookup uses the existing rolled-up tree")
        try check(scoped.account(at: "Holdings:WalletExtra")?.totals.values == ["CAD": 700],
                  "A journal filter must not change report balances")
        try check(scoped.account(at: "Holdings:WalletEx") == nil &&
                  scoped.account(at: "Holdings:Wallet:Missing") == nil && scoped.account(at: "Assets") == nil,
                  "Missing exact paths must not return a prefix sibling or a renamed root")
        try check(scoped.account(at: "Holdings")?.totals.values == ["CAD": 810, "USD": 4] &&
                  scoped.account(at: "Income")?.path == "Income",
                  "Lookup supports both custom and default category roots")
        try check(scoped.account(at: "Income:Work")?.totals.values == ["CAD": 735] &&
                  scoped.account(at: "Expenses:Food")?.totals.values == ["CAD": 15],
                  "Income and expense totals include only activity within the period")

        let scopedRows = scoped.journal.flatMap(\.rows)
        try check(scopedRows.map { $0.transaction.narration } == ["Descendant posting", "Signed split", "Parent posting"],
                  "Scoped register includes parent and descendants, not a same-prefix sibling or out-of-period entries")
        let journal = LedgerReports.make(document: document, period: period, mode: .cost, filter: nil)
        try check(journal.journal.flatMap(\.rows).map { $0.transaction.narration } ==
                  ["Descendant posting", "Prefix sibling only", "Signed split", "Parent posting"],
                  "Nil filter keeps the all-account Journal")

        let converted = LedgerReports.make(document: document, period: period, mode: .cad, filter: path)
        try check(converted.account(at: path)?.totals.values == ["CAD": 118],
                  "Account lookup keeps the report's existing valuation")
        let convertedRows = converted.journal.flatMap(\.rows)
        try check(scopedRows[0].summary == LedgerAmount(number: 5, currency: "CAD") &&
                  scopedRows[2].summary == LedgerAmount(number: 30, currency: "CAD") &&
                  scopedRows[1].summary == nil &&
                  scopedRows[1].scopedTotals?.values == ["CAD": -15, "USD": 4] &&
                  convertedRows[1].summary == LedgerAmount(number: -7, currency: "CAD"),
                  "Filtered rows carry exact signed leg totals; mixed-currency cost keeps summary nil with scopedTotals populated")

        let incomeScoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: "Income:Work")
        try check(incomeScoped.journal.flatMap(\.rows).compactMap(\.summary) == [
            LedgerAmount(number: -5, currency: "CAD"),
            LedgerAmount(number: -700, currency: "CAD"),
            LedgerAmount(number: -30, currency: "CAD")
        ], "Income register rows carry negative leg totals matching the account sign")

        let expenseScoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: "Expenses:Food")
        try check(expenseScoped.journal.flatMap(\.rows).compactMap(\.summary) == [
            LedgerAmount(number: 15, currency: "CAD")
        ], "Expense register rows carry only the expense leg total with positive sign")
        let original = document.transactions.first { $0.narration == "Signed split" }!
        for row in [scopedRows[1], convertedRows[1]] {
            let transaction = row.transaction
            try check(transaction.postings.map(\.account) ==
                      ["Holdings:Wallet:Cash", path, "Expenses:Food", "Holdings:Wallet:Cash", "Equity:Opening"] &&
                      transaction.postings.compactMap(\.units) == [
                        .init(number: -12, currency: "CAD"), .init(number: -3, currency: "CAD"),
                        .init(number: 15, currency: "CAD"), .init(number: 4, currency: "USD"),
                        .init(number: -4, currency: "USD")
                      ], "Scoped rows retain every full account name and signed, multi-currency posting, including unmatched legs")
            try check(transaction.id == original.id && transaction.date == original.date &&
                      transaction.flag == original.flag && transaction.payee == original.payee &&
                      transaction.narration == original.narration && transaction.tags == original.tags &&
                      transaction.source == original.source &&
                      transaction.postings.map(\.positions) == original.postings.map(\.positions),
                      "Journal rows retain the original transaction payload rather than projected postings")
        }
    }

    private static func balanceAssertionRegisterChecks() throws {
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
        try check(document.notices.count == 1 && document.balanceAssertions.count == 6,
                  "Document records all balance assertions including failures")
        let failed = document.balanceAssertions.first { $0.account == "Assets:Savings" }
        try check(failed?.passed == false && failed?.actual == 0 && failed?.amount == LedgerAmount(number: 500, currency: "CAD"),
                  "Failed balance assertion records mismatch and actual balance")

        let period = LedgerPeriod(start: LedgerDates.parse("2025-02-01"), end: LedgerDates.parse("2025-02-28")!)
        let journal = LedgerReports.make(document: document, period: period, mode: .cad, filter: nil)
        try check(journal.journal.map(\.date) == [
            LedgerDates.parse("2025-02-10")!,
            LedgerDates.parse("2025-02-01")!
        ], "Journal includes assertion-only days and mixed days in reverse-chronological order")
        try check(journal.journal[0].rows.isEmpty && journal.journal[0].assertions.map(\.account) == ["Assets:Savings"],
                  "Assertion-only day renders assertions with empty transaction rows")
        try check(journal.journal[1].rows.map { $0.transaction.narration } == ["Same-day spending"],
                  "Mixed day retains transactions above start-of-day assertions")
        try check(journal.journal[1].assertions.map(\.account) == [
            "Assets:Wallet", "Assets:Wallet:Cash", "Assets:WalletExtra"
        ], "Same-day adjacent balance assertions preserve source order")
        try check(journal.journal[1].assertions[1].amount == LedgerAmount(number: 10, currency: "USD") &&
                  journal.journal[1].assertions[1].tolerance == Decimal(string: "0.05"),
                  "Converted report keeps balance assertions in their exact asserted currency and tolerance")

        let scoped = LedgerReports.make(document: document, period: period, mode: .cost, filter: "Assets:Wallet")
        try check(scoped.journal.map(\.date) == [LedgerDates.parse("2025-02-01")!],
                  "Scoped register excludes unrelated accounts and out-of-period assertions")
        try check(scoped.journal[0].assertions.map(\.account) == ["Assets:Wallet", "Assets:Wallet:Cash"],
                  "Scoped register includes parent and descendant assertions, excluding prefix siblings")

        // Unbounded journal includes all transactions and assertions across all dates.
        let unboundedJournal = LedgerReports.journal(document: document)
        try check(unboundedJournal.map(\.date) == [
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
        try check(unboundedWallet.points.isEmpty &&
                  unboundedWallet.account(at: "Assets:Wallet")?.totals.values == scoped.account(at: "Assets:Wallet")?.totals.values,
                  "Chartless unbounded balance account report matches exact account balance as of end")
        try check(unboundedWallet.journal.map(\.date) == [
            LedgerDates.parse("2025-02-01")!,
            LedgerDates.parse("2025-01-20")!,
            LedgerDates.parse("2025-01-15")!
        ], "Unbounded balance account register scrolls back through all prior activity and assertions")
    }

    private static func transactionSummaries() throws {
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
        try check(document.notices.isEmpty, "Summary fixture must book cleanly")

        let dinner = LedgerTransactionSummary.make(for: document.transactions[0], preferredCurrency: "CAD")
        try check(dinner.magnitude == LedgerAmount(number: Decimal(string: "68.40")!, currency: "CAD"),
                  "Two-leg magnitude equals transaction debit total")
        try check(dinner.legs == [
            .init(account: "Expenses:Food:Restaurants", directions: [.up]),
            .init(account: "Liabilities:Card", directions: [.down])
        ], "Debits (↑) appear before credits (↓) regardless of source order")

        let payroll = LedgerTransactionSummary.make(for: document.transactions[1], preferredCurrency: "CAD")
        try check(payroll.magnitude == LedgerAmount(number: 4000, currency: "CAD"),
                  "Split transaction magnitude equals total debit volume")
        try check(payroll.legs == [
            .init(account: "Assets:Chequing", directions: [.up]),
            .init(account: "Expenses:Taxes", directions: [.up]),
            .init(account: "Income:Salary", directions: [.down])
        ], "Multi-leg splits preserve all directional legs")

        let sell = LedgerTransactionSummary.make(for: document.transactions[3], preferredCurrency: "CAD")
        try check(sell.magnitude == LedgerAmount(number: 550, currency: "CAD"),
                  "Lot reduction uses booked weights for single CAD magnitude")
        try check(sell.legs == [
            .init(account: "Assets:Broker", directions: [.up, .down]),
            .init(account: "Income:CapitalGains", directions: [.down])
        ], "Same-account multi-currency legs dedupe the account name and keep exact arrows")
        try check(sell.legs[0].arrows == "↑↓", "Deduped leg formats both arrows compactly")
    }

    private static func chartScales() throws {
        let incomeScale = StatementChartScale.make(values: [-45_000, 0, 102_000], balance: false)
        try check(incomeScale.domain.lowerBound > -60_000 && incomeScale.domain.upperBound < 120_000,
                  "Income scale should stay tight around data instead of expanding to -100K...200K")
        try check(incomeScale.ticks == [-50_000, 0, 50_000, 100_000],
                  "Income scale should pick clean 50K ticks including zero")

        let balanceScale = StatementChartScale.make(values: [1_600_000, 1_750_000, 1_890_000], balance: true)
        try check(balanceScale.domain.lowerBound > 1_550_000 && balanceScale.domain.upperBound < 1_940_000,
                  "Balance scale should fill vertical space tightly")
        try check(balanceScale.ticks == [1_600_000, 1_700_000, 1_800_000, 1_900_000],
                  "Balance scale should pick clean 100K interior ticks")

        let zeroBasedBalance = StatementChartScale.make(values: [0, 38_000, 78_952], balance: true)
        try check(zeroBasedBalance.domain.lowerBound == 0,
                  "Non-negative balance series must not waste space below zero")
        try check(zeroBasedBalance.ticks == [0, 25_000, 50_000, 75_000],
                  "Non-negative balance series should use clean 25K ticks")

        let months11 = LedgerChartCadence.monthly.bucketEnds(from: LedgerDates.parse("2026-01-01")!,
                                                             through: LedgerDates.parse("2026-11-28")!)
        let yearTicks = StatementChartXAxis.make(dates: months11, cadence: .monthly)
        try check(yearTicks.count == 11 && yearTicks.first?.label == "Jan" && yearTicks.last?.label == "Nov",
                  "Single-year monthly chart labels every month cleanly")

        let multiYear = LedgerChartCadence.monthly.bucketEnds(from: LedgerDates.parse("2021-01-01")!,
                                                              through: LedgerDates.parse("2026-11-28")!)
        let multiYearTicks = StatementChartXAxis.make(dates: multiYear, cadence: .monthly)
        try check(multiYearTicks.map(\.label) == ["2021", "2022", "2023", "2024", "2025", "2026"],
                  "Multi-year monthly chart labels each year")

        let days28 = LedgerChartCadence.daily.bucketEnds(from: LedgerDates.parse("2026-11-01")!,
                                                         through: LedgerDates.parse("2026-11-28")!)
        let dayTicks = StatementChartXAxis.make(dates: days28, cadence: .daily)
        try check(dayTicks.map(\.label) == ["Nov 1", "5", "10", "15", "20", "25"],
                  "Single-month daily chart shows month start plus 5-day milestones")

        let days90 = LedgerChartCadence.daily.bucketEnds(from: LedgerDates.parse("2026-08-28")!,
                                                         through: LedgerDates.parse("2026-11-28")!)
        let quarterTicks = StatementChartXAxis.make(dates: days90, cadence: .daily)
        try check(quarterTicks.map(\.label) == ["Sep", "15", "Oct", "15", "Nov", "15"],
                  "Three-month daily chart labels month boundaries and mid-month ticks")

        // Balance chart cutoff: incomplete periods stop on today rather than flatlining to period end.
        let decDays = LedgerChartCadence.daily.bucketEnds(from: LedgerDates.parse("2026-12-01")!,
                                                          through: LedgerDates.parse("2026-12-31")!)
        try check(StatementChartCutoff.plottedCount(dates: decDays, cadence: .daily,
                                                    periodStart: LedgerDates.parse("2026-12-01"),
                                                    today: LedgerDates.parse("2026-12-12")!) == 12,
                  "Incomplete daily month stops on today")
        try check(StatementChartCutoff.plottedCount(dates: decDays, cadence: .daily,
                                                    periodStart: LedgerDates.parse("2026-12-01"),
                                                    today: LedgerDates.parse("2026-12-01")!) == 1,
                  "First day of month plots only day 1")
        try check(StatementChartCutoff.plottedCount(dates: decDays, cadence: .daily,
                                                    periodStart: LedgerDates.parse("2026-12-01"),
                                                    today: LedgerDates.parse("2026-12-31")!) == 31,
                  "Complete daily month plots every day")
        try check(StatementChartCutoff.plottedCount(dates: decDays, cadence: .daily,
                                                    periodStart: LedgerDates.parse("2026-12-01"),
                                                    today: LedgerDates.parse("2026-11-30")!) == 0,
                  "Future-only daily period plots no balance points")

        let yearMonths = LedgerChartCadence.monthly.bucketEnds(from: LedgerDates.parse("2026-01-01")!,
                                                               through: LedgerDates.parse("2026-12-31")!)
        try check(StatementChartCutoff.plottedCount(dates: yearMonths, cadence: .monthly,
                                                    periodStart: LedgerDates.parse("2026-01-01"),
                                                    today: LedgerDates.parse("2026-06-15")!) == 6,
                  "Incomplete monthly year stops at the current month")
        let futureMidMonth = LedgerChartCadence.monthly.bucketEnds(from: LedgerDates.parse("2026-06-20")!,
                                                                   through: LedgerDates.parse("2026-12-31")!)
        try check(StatementChartCutoff.plottedCount(dates: futureMidMonth, cadence: .monthly,
                                                    periodStart: LedgerDates.parse("2026-06-20"),
                                                    today: LedgerDates.parse("2026-06-15")!) == 0,
                  "Future monthly period starting later in the current month plots no points")
    }

    private static func chartRanges() throws {
        try check(StatementChartRange.resolve(first: 0.2, second: 3.6, count: 5) == 0...4,
                  "Range resolve rounds and orders indices ascending")
        try check(StatementChartRange.resolve(first: 9.5, second: -2.0, count: 5) == 0...4,
                  "Range resolve clamps out-of-bounds touches and reverses order")
        try check(StatementChartRange.resolve(first: 2.1, second: 2.3, count: 5) == 2...2,
                  "Range resolve keeps a zero-width range when both fingers share a point")
        try check(StatementChartRange.resolve(first: 0, second: 0, count: 1) == nil &&
                  StatementChartRange.resolve(first: 0, second: 1, count: 0) == nil &&
                  StatementChartRange.resolve(first: .nan, second: 2, count: 5) == nil,
                  "Range resolve rejects charts with fewer than two points or non-finite inputs")

        let d1 = LedgerDates.parse("2026-01-31")!
        let d2 = LedgerDates.parse("2026-02-28")!
        let d3 = LedgerDates.parse("2026-03-31")!
        var nw1 = LedgerTotals(); nw1.add(.init(number: 1000, currency: "CAD")); nw1.add(.init(number: -500, currency: "USD"))
        var nw2 = LedgerTotals(); nw2.add(.init(number: 1100, currency: "CAD")); nw2.add(.init(number: -200, currency: "USD"))
        var nw3 = LedgerTotals(); nw3.add(.init(number: 1250, currency: "CAD")); nw3.add(.init(number: 100, currency: "USD"))
        var inc1 = LedgerTotals(); inc1.add(.init(number: -3000, currency: "CAD"))
        var exp1 = LedgerTotals(); exp1.add(.init(number: 1800, currency: "CAD"))
        var inc2 = LedgerTotals(); inc2.add(.init(number: -3200, currency: "CAD"))
        var exp2 = LedgerTotals(); exp2.add(.init(number: 2500, currency: "CAD"))
        var inc3 = LedgerTotals(); inc3.add(.init(number: -500, currency: "CAD"))
        var exp3 = LedgerTotals(); exp3.add(.init(number: 900, currency: "CAD"))
        let points = [
            LedgerChartPoint(date: d1, income: inc1, expenses: exp1, netWorth: nw1),
            LedgerChartPoint(date: d2, income: inc2, expenses: exp2, netWorth: nw2),
            LedgerChartPoint(date: d3, income: inc3, expenses: exp3, netWorth: nw3)
        ]

        let positive = StatementChartRange.balanceDelta(points: points, range: 0...2, currency: "CAD")
        try check(positive?.start == 1000 && positive?.end == 1250 && positive?.delta == 250,
                  "Balance delta computes start, end, and exact difference")
        try check(positive?.percent.map { abs($0 - 0.25) < 1e-9 } == true,
                  "Positive starting balance computes percentage change")

        let fromNegative = StatementChartRange.balanceDelta(points: points, range: 0...2, currency: "USD")
        try check(fromNegative?.delta == 600 && fromNegative?.percent == nil,
                  "Negative starting balance omits percent change")

        let fromZero = StatementChartRange.balanceDelta(points: points, range: 0...1, currency: "EUR")
        try check(fromZero == .init(start: 0, end: 0, delta: 0, percent: nil),
                  "Missing currency defaults to zero and omits percent change")

        let flow = StatementChartRange.flowSummary(points: points, range: 0...2, currency: "CAD")
        try check(flow == .init(income: 6700, expenses: 5200, net: 1500),
                  "Flow summary sums income (negated from ledger sign), expenses, and net across inclusive range")
        let singleFlow = StatementChartRange.flowSummary(points: points, range: 2...2, currency: "CAD")
        try check(singleFlow == .init(income: 500, expenses: 900, net: -400),
                  "Single-point flow summary returns that bucket's income, expenses, and net")
        try check(StatementChartRange.balanceDelta(points: points, range: 0...3, currency: "CAD") == nil &&
                  StatementChartRange.flowSummary(points: points, range: 0...3, currency: "CAD") == nil,
                  "Out-of-bounds range returns nil")
    }

    private static func multiCurrencyPresentation() throws {
        var totals = LedgerTotals()
        totals.add(.init(number: 10, currency: "VWO"))
        totals.add(.init(number: 3, currency: "AGG"))
        totals.add(.init(number: 161, currency: "USD"))
        totals.add(.init(number: 50, currency: "EUR"))
        totals.add(.init(number: 1000, currency: "CAD"))
        totals.add(.init(number: 7, currency: "BNDX"))

        let ordered = totals.amounts(preferred: "CAD")
        try check(ordered.map(\.currency) == ["CAD", "EUR", "USD", "AGG", "BNDX", "VWO"],
                  "Preferred currency comes first, followed by other fiat currencies alphabetically, then commodities alphabetically")

        var usdOnly = LedgerTotals()
        usdOnly.add(.init(number: 7, currency: "BNDX"))
        usdOnly.add(.init(number: 161, currency: "USD"))
        usdOnly.add(.init(number: 3, currency: "AGG"))
        try check(usdOnly.amounts(preferred: "CAD").map(\.currency) == ["USD", "AGG", "BNDX"],
                  "When preferred currency is absent, fiat currencies still precede commodities")

        let empty = LedgerAmountPreview.make(from: [], maxLines: 3)
        try check(empty.visible.isEmpty && empty.hiddenCount == 0 && !empty.isTruncated,
                  "Empty preview stays empty")

        let two = LedgerAmountPreview.make(from: Array(ordered.prefix(2)), maxLines: 3)
        try check(two.visible.count == 2 && two.hiddenCount == 0 && !two.isTruncated,
                  "Lists within maxLines are not truncated")

        let three = LedgerAmountPreview.make(from: Array(ordered.prefix(3)), maxLines: 3)
        try check(three.visible.count == 3 && three.hiddenCount == 0 && !three.isTruncated,
                  "Lists equal to maxLines show all items instead of '+1 more'")

        let four = LedgerAmountPreview.make(from: Array(ordered.prefix(4)), maxLines: 3)
        try check(four.visible.map(\.currency) == ["CAD", "EUR"] && four.hiddenCount == 2 && four.isTruncated,
                  "Lists exceeding maxLines keep maxLines-1 items plus the exact hidden count")

        let six = LedgerAmountPreview.make(from: ordered, maxLines: 3)
        try check(six.visible.map(\.currency) == ["CAD", "EUR"] && six.hiddenCount == 4 && six.isTruncated,
                  "Large lists stay bounded to maxLines total rows")

        // Multi-line Balance Sheet currency selection
        let day1 = LedgerDates.parse("2026-01-31")!
        let day2 = LedgerDates.parse("2026-02-28")!
        var nw1 = LedgerTotals()
        nw1.add(.init(number: 10_000, currency: "CAD"))
        nw1.add(.init(number: 500, currency: "USD"))
        nw1.add(.init(number: 3, currency: "AGG"))
        nw1.add(.init(number: 60, currency: "BNDX"))
        nw1.add(.init(number: 500, currency: "VEA"))
        nw1.add(.init(number: 7_700, currency: "WSRD"))
        nw1.add(.init(number: 5_200, currency: "WSRI"))
        nw1.add(.init(number: Decimal(string: "0.01")!, currency: "IWO"))

        var nw2 = nw1
        nw2.add(.init(number: 250, currency: "CAD"))
        let chartPoints = [
            LedgerChartPoint(date: day1, netWorth: nw1),
            LedgerChartPoint(date: day2, netWorth: nw2)
        ]
        let allCodes = ["CAD", "USD", "AGG", "BNDX", "IWO", "VEA", "WSRD", "WSRI"]

        let unitsDefault = StatementCurrencySelection.defaultSelection(codes: allCodes, mode: .units, points: chartPoints)
        try check(unitsDefault == ["CAD", "USD", "VEA", "WSRD", "WSRI"],
                  "Units mode defaults to up to 5 currencies (fiat + largest holdings) in canonical order")

        let smallUnits = StatementCurrencySelection.defaultSelection(codes: ["CAD", "VEQT"], mode: .units, points: chartPoints)
        try check(smallUnits == ["CAD", "VEQT"],
                  "Units mode selects all currencies when count is within the default limit")

        let costDefault = StatementCurrencySelection.defaultSelection(codes: allCodes, mode: .cost, points: chartPoints)
        try check(costDefault == ["CAD", "USD"],
                  "Cost mode defaults to all cash currencies in canonical order")

        let marketDefault = StatementCurrencySelection.defaultSelection(codes: allCodes, mode: .market, points: chartPoints)
        try check(marketDefault == ["CAD", "USD"],
                  "Market mode defaults to all cash currencies in canonical order")

        let costNoCash = StatementCurrencySelection.defaultSelection(codes: ["AGG", "BNDX"], mode: .cost, points: chartPoints)
        try check(costNoCash == ["AGG"],
                  "Cost mode falls back to the first currency when no cash currencies are present")

        let cadDefault = StatementCurrencySelection.defaultSelection(codes: allCodes, mode: .cad, points: chartPoints)
        try check(cadDefault == ["CAD"],
                  "Converted CAD/USD modes default to the target currency")

        let drilled = StatementCurrencySelection.resolved(
            codes: allCodes,
            selected: ["BNDX", "AGG", "MISSING"],
            mode: .units,
            points: chartPoints
        )
        try check(drilled == ["AGG", "BNDX"],
                  "Custom selection keeps valid currencies in canonical order and ignores missing codes")

        let emptyFallback = StatementCurrencySelection.resolved(
            codes: allCodes,
            selected: ["MISSING"],
            mode: .units,
            points: chartPoints
        )
        try check(emptyFallback == unitsDefault,
                  "Invalid or empty selection falls back cleanly to the default selection")

        try check(StatementCurrencySelection.pickerLabel(active: ["CAD"], total: 8) == "CAD" &&
                  StatementCurrencySelection.pickerLabel(active: ["CAD", "USD"], total: 8) == "CAD, USD" &&
                  StatementCurrencySelection.pickerLabel(active: ["CAD", "USD", "VEA"], total: 8) == "3 of 8" &&
                  StatementCurrencySelection.pickerLabel(active: allCodes, total: 8) == "All (8)",
                  "Picker label formats single, pair, partial subset, and full selections concisely")
    }

    private static func accountTableCollapsing() throws {
        let document = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            2025-01-01 custom "fava-option" "collapse-pattern" "^Equity$"
            2025-01-01 open Assets:Desjardins:Chequing
            2025-01-01 open Assets:Canada:TD:Chequing
            2025-01-01 open Assets:Canada:TD:Savings
            2025-01-01 open Assets:Deep:One:Two:Leaf
            2025-01-01 open Assets:Wallet
            2025-01-01 open Assets:Wallet:Cash
            2025-01-01 open Assets:Group:Direct
            2025-01-01 open Assets:Group:Direct:Sub
            2025-01-01 open Equity:OpeningBalances
            2025-01-01 open Income:Employer:Salary
            2025-01-01 open Expenses:Food:Restaurants
            2025-01-01 open Expenses:Housing:Rent
            2025-01-01 open Expenses:Housing:Utilities

            2025-02-01 * "Setup"
              Assets:Desjardins:Chequing  1000 CAD
              Assets:Canada:TD:Chequing  400 CAD
              Assets:Canada:TD:Savings  600 CAD
              Assets:Deep:One:Two:Leaf  250 CAD
              Assets:Wallet  100 CAD
              Assets:Wallet:Cash  50 CAD
              Assets:Group:Direct  80 CAD
              Assets:Group:Direct:Sub  20 CAD
              Equity:OpeningBalances  -2500 CAD

            2025-02-05 * "Pay"
              Assets:Desjardins:Chequing  3000 CAD
              Income:Employer:Salary  -3000 CAD

            2025-02-10 * "Bills"
              Expenses:Food:Restaurants  65 CAD
              Expenses:Housing:Rent  2000 CAD
              Expenses:Housing:Utilities  100 CAD
              Assets:Desjardins:Chequing  -2165 CAD
            """.utf8))
        try check(document.notices.isEmpty, "Account table collapsing fixture must book cleanly")
        let period = LedgerPeriod(start: LedgerDates.parse("2025-02-01"), end: LedgerDates.parse("2025-02-28")!)
        let report = LedgerReports.make(document: document, period: period, mode: .cost, filter: nil)

        struct RowSpec: Equatable {
            var label: String
            var depth: Int
            var path: String
            var isLeaf: Bool
        }
        func specs(_ rows: [LedgerAccountTableRow]) -> [RowSpec] {
            rows.map { RowSpec(label: $0.label, depth: $0.depth, path: $0.node.path, isLeaf: $0.node.children.isEmpty) }
        }

        // Balance sheet: Assets
        let assets = try LupineChecks.require(report.sections[.assets], "Assets root must exist")
        let assetRows = LedgerAccountTableRows.make(root: assets, defaults: report.defaultCollapsed, overrides: [:])
        try check(specs(assetRows) == [
            RowSpec(label: "Assets", depth: 0, path: "Assets", isLeaf: false),
            RowSpec(label: "Canada › TD", depth: 1, path: "Assets:Canada:TD", isLeaf: false),
            RowSpec(label: "Chequing", depth: 2, path: "Assets:Canada:TD:Chequing", isLeaf: true),
            RowSpec(label: "Savings", depth: 2, path: "Assets:Canada:TD:Savings", isLeaf: true),
            RowSpec(label: "Deep › One › Two › Leaf", depth: 1, path: "Assets:Deep:One:Two:Leaf", isLeaf: true),
            RowSpec(label: "Desjardins › Chequing", depth: 1, path: "Assets:Desjardins:Chequing", isLeaf: true),
            RowSpec(label: "Group › Direct", depth: 1, path: "Assets:Group:Direct", isLeaf: false),
            RowSpec(label: "Sub", depth: 2, path: "Assets:Group:Direct:Sub", isLeaf: true),
            RowSpec(label: "Wallet", depth: 1, path: "Assets:Wallet", isLeaf: false),
            RowSpec(label: "Cash", depth: 2, path: "Assets:Wallet:Cash", isLeaf: true)
        ], "Single-child chains collapse into breadcrumbs while preserving roots, multi-child branches, and direct-activity parents")

        // Collapsing a single-child prefix before a multi-child branch honors defaults on any path in the chain.
        let collapsedByIntermediate = LedgerAccountTableRows.make(
            root: assets,
            defaults: ["Assets:Canada"],
            overrides: [:]
        )
        try check(!collapsedByIntermediate.contains { $0.node.path == "Assets:Canada:TD:Chequing" } &&
                  collapsedByIntermediate.contains { $0.label == "Canada › TD" && $0.depth == 1 },
                  "Default collapse on an intermediate path collapses the merged branch row")

        let expandedOverride = LedgerAccountTableRows.make(
            root: assets,
            defaults: ["Assets:Canada"],
            overrides: ["Assets:Canada:TD": false]
        )
        try check(expandedOverride.contains { $0.node.path == "Assets:Canada:TD:Chequing" },
                  "User override on the merged row's terminal path overrides an intermediate default")

        let intermediateOverride = LedgerAccountTableRows.make(
            root: assets,
            defaults: [],
            overrides: ["Assets:Canada": true]
        )
        try check(!intermediateOverride.contains { $0.node.path == "Assets:Canada:TD:Chequing" },
                  "Existing override on a collapsed intermediate path is respected until toggled")

        // Section root with only one child never merges into its child.
        let equity = try LupineChecks.require(report.sections[.equity], "Equity root must exist")
        let equityDefault = LedgerAccountTableRows.make(root: equity, defaults: report.defaultCollapsed, overrides: [:])
        try check(specs(equityDefault) == [
            RowSpec(label: "Equity", depth: 0, path: "Equity", isLeaf: false)
        ], "Collapsed single-child section root stays a collapsed root header")

        let equityExpanded = LedgerAccountTableRows.make(root: equity, defaults: [], overrides: [:])
        try check(specs(equityExpanded) == [
            RowSpec(label: "Equity", depth: 0, path: "Equity", isLeaf: false),
            RowSpec(label: "Opening Balances", depth: 1, path: "Equity:OpeningBalances", isLeaf: true)
        ], "Expanded section root does not merge with its single child")

        // Income statement: Income & Expenses
        let income = try LupineChecks.require(report.sections[.income], "Income root must exist")
        let incomeRows = LedgerAccountTableRows.make(root: income, defaults: [], overrides: [:])
        try check(specs(incomeRows) == [
            RowSpec(label: "Income", depth: 0, path: "Income", isLeaf: false),
            RowSpec(label: "Employer › Salary", depth: 1, path: "Income:Employer:Salary", isLeaf: true)
        ], "Income overview collapses single-child subaccount chains beneath the Income root")

        let expenses = try LupineChecks.require(report.sections[.expenses], "Expenses root must exist")
        let expenseRows = LedgerAccountTableRows.make(root: expenses, defaults: [], overrides: [:])
        try check(specs(expenseRows) == [
            RowSpec(label: "Expenses", depth: 0, path: "Expenses", isLeaf: false),
            RowSpec(label: "Food › Restaurants", depth: 1, path: "Expenses:Food:Restaurants", isLeaf: true),
            RowSpec(label: "Housing", depth: 1, path: "Expenses:Housing", isLeaf: false),
            RowSpec(label: "Rent", depth: 2, path: "Expenses:Housing:Rent", isLeaf: true),
            RowSpec(label: "Utilities", depth: 2, path: "Expenses:Housing:Utilities", isLeaf: true)
        ], "Expenses overview collapses single-child groups while keeping multi-child groups expandable")
    }

    private static func registerJumpTargets() throws {
        let document = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            2025-01-01 open Assets:Bank:Chequing
            2025-01-01 open Expenses:Food
            2025-01-01 open Expenses:Tip

            2025-02-01 * "Cafe"
              Expenses:Food  12 CAD
              Expenses:Tip  3 CAD
              Assets:Bank:Chequing  -10 CAD
              Assets:Bank:Chequing  -5 CAD

            2025-02-02 * "Self-transfer"
              Assets:Bank:Chequing  10 CAD
              Assets:Bank:Chequing  -10 CAD
            """.utf8))
        let split = try LupineChecks.require(document.transactions.first { $0.narration == "Cafe" }, "Split tx must exist")
        try check(
            LedgerRegisterJumpTargets.accounts(for: split, currentAccount: nil) == ["Expenses:Food", "Expenses:Tip", "Assets:Bank:Chequing"],
            "Top-level journal lists all unique posting accounts in order"
        )
        try check(
            LedgerRegisterJumpTargets.accounts(for: split, currentAccount: "Assets:Bank:Chequing") == ["Expenses:Food", "Expenses:Tip"],
            "Account register omits the current account"
        )
        try check(
            LedgerRegisterJumpTargets.accounts(for: split, currentAccount: "Assets:Bank") == ["Expenses:Food", "Expenses:Tip", "Assets:Bank:Chequing"],
            "Parent account register keeps child accounts as jump targets"
        )
        let selfOnly = try LupineChecks.require(document.transactions.first { $0.narration == "Self-transfer" }, "Self tx must exist")
        try check(
            LedgerRegisterJumpTargets.accounts(for: selfOnly, currentAccount: "Assets:Bank:Chequing").isEmpty,
            "Transaction with only the current account has no jump targets"
        )
    }
}
