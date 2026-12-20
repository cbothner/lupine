import Darwin
import Foundation

@main
struct LupineChecks {
    private struct Suite {
        let name: String
        let run: @MainActor () async throws -> Void
    }

    @MainActor static func main() async {
        let suites: [Suite] = [
            Suite(name: "core", run: runCore),
            Suite(name: "store", run: StoreChecks.run),
            Suite(name: "budget", run: BudgetChecks.run),
            Suite(name: "presentation", run: PresentationChecks.run),
            Suite(name: "import", run: ImportChecks.run)
        ]

        var selectedNames: [String] = []
        var listOnly = false
        var args = Array(CommandLine.arguments.dropFirst())
        while let arg = args.first {
            args.removeFirst()
            switch arg {
            case "--list":
                listOnly = true
            case "--only":
                guard let value = args.first, !value.isEmpty else {
                    fputs("Error: --only requires a suite name (available: \(suites.map(\.name).joined(separator: ", ")))\n", stderr)
                    exit(2)
                }
                args.removeFirst()
                selectedNames.append(contentsOf: value.split(separator: ",").map(String.init))
            default:
                fputs("Error: unknown argument '\(arg)'\n", stderr)
                exit(2)
            }
        }

        if listOnly {
            for suite in suites { print(suite.name) }
            return
        }

        let selected: [Suite]
        if selectedNames.isEmpty {
            selected = suites
        } else {
            let valid = Set(suites.map(\.name))
            let unknown = selectedNames.filter { !valid.contains($0) }
            if !unknown.isEmpty {
                fputs("Error: unknown suite(s): \(unknown.joined(separator: ", ")) (available: \(suites.map(\.name).joined(separator: ", ")))\n", stderr)
                exit(2)
            }
            let wanted = Set(selectedNames)
            selected = suites.filter { wanted.contains($0.name) }
        }

        let clock = ContinuousClock()
        let start = clock.now
        var failures: [(String, Error)] = []
        for suite in selected {
            let suiteStart = clock.now
            do {
                try await suite.run()
                let elapsed = suiteStart.duration(to: clock.now)
                let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                print(String(format: "  [PASS] %@ (%.0f ms)", suite.name, ms))
            } catch {
                let elapsed = suiteStart.duration(to: clock.now)
                let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                fputs(String(format: "  [FAIL] %@ (%.0f ms): %@\n", suite.name, ms, String(describing: error)), stderr)
                failures.append((suite.name, error))
            }
        }

        let total = start.duration(to: clock.now)
        let totalSeconds = Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18
        if failures.isEmpty {
            print(String(format: "All %d suite(s) passed in %.2fs", selected.count, totalSeconds))
        } else {
            fputs(String(format: "%d of %d suite(s) failed in %.2fs\n", failures.count, selected.count, totalSeconds), stderr)
            exit(1)
        }
    }

    @MainActor static func runCore() async throws {
        try parsing()
        try filesAndReports()
        try additionalFeatures()
        try chartBuckets()
        try transactionEntry()
        try await priceUpdates()
        let today = LedgerDates.parse("2025-11-28")!
        let demo = SampleLedger.load(SampleLedger.text(today: today))
        try check(demo.notices.isEmpty && demo.transactions.count == 201, "sample ledger books without notices")
    }

    static func parsing() throws {
        try check(LedgerDates.parse("2024-02-29") != nil && LedgerDates.parse("2025-02-29") == nil, "calendar dates")
        try check(LedgerDates.parse("2000-02-29") != nil && LedgerDates.parse("1900-02-29") == nil &&
                  LedgerDates.parse("0000-01-01") == nil && LedgerDates.parse("2024-04-31") == nil &&
                  LedgerDates.parse("2024-1-01") == nil, "leap year and invalid dates")
        for sample in ["1970-01-01", "1999-12-31", "2024-03-10", "2024-11-03", "2026-06-15", "2040-02-29"] {
            let parsed = try require(LedgerDates.parse(sample), "parse \(sample)")
            let comps = sample.split(separator: "-").map { Int($0)! }
            let calDate = LedgerDates.calendar.date(from: DateComponents(year: comps[0], month: comps[1], day: comps[2]))!
            try check(parsed == calDate && LedgerDates.iso(parsed) == sample &&
                      LedgerYearMonth(parsed) == LedgerYearMonth(year: comps[0], month: comps[1]),
                      "fast date matches Calendar for \(sample)")
        }
        try check(Beancount.decimal("-(3.50 + 1) * 2") == -9, "amount expressions")
        try check(Beancount.decimal("1,205.38") == Decimal(string: "1205.38"), "grouped decimals")
        try check(Beancount.decimal(".5") == Decimal(string: "0.5") &&
                  Beancount.decimal("10.") == 10 &&
                  Beancount.decimal("-0.00") == 0 &&
                  Beancount.decimal("1,234,567.89") == Decimal(string: "1234567.89") &&
                  Beancount.decimal("10000000000000000000") == Decimal(string: "10000000000000000000") &&
                  Beancount.decimal("30.38513487516883442987118971") == Decimal(string: "30.38513487516883442987118971") &&
                  Beancount.decimal("1,23") == nil &&
                  Beancount.decimal("1234,567") == nil &&
                  Beancount.decimal("1,2345") == nil &&
                  Beancount.decimal(".") == nil, "fast decimal edge cases and invalid groupings")
        try check(Beancount.decimal("3 / 0") == nil && Beancount.decimal("1.2abc") == nil, "invalid expressions")
        try check(Beancount.validAccount("Assets:Épargne") && Beancount.validAccount("Expenses:Café") &&
                  !Beancount.validAccount("assets:Cash") && !Beancount.validAccount("Assets:"), "Unicode and ASCII account validation")
        var sum = FastDecimalSum()
        sum.add(Decimal(string: "10.50")!)
        sum.add(Decimal(string: "0.000241")!)
        sum.add(Decimal(string: "5000000000.25")!)
        sum.addNegated(Decimal(string: "5000000010.750241")!)
        try check(sum.isExactZero && sum.decimalValue == 0, "FastDecimalSum mixes cents, high precision, and large values losslessly")
        // Verify LedgerMath.booked matches 28-digit half-even rounding for 26..38-digit decimals (_length 6, 7, 8).
        for (raw, expected) in [
            ("12345678901234567890123456", "12345678901234567890123456"),
            ("1234567890123456789012345678", "1234567890123456789012345678"),
            ("1.2345678901234567890123456785", "1.234567890123456789012345678"),
            ("1.2345678901234567890123456795", "1.23456789012345678901234568"),
            ("30.38513487516883442987118971234567", "30.38513487516883442987118971")
        ] {
            let input = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX"))!
            let want = Decimal(string: expected, locale: Locale(identifier: "en_US_POSIX"))!
            try check(LedgerMath.booked(input) == want, "LedgerMath.booked(\(raw))")
        }
        let source = """
            2024-01-02 ! "\(escapeExample)" "Description; with semicolon" #trip ^booking ; comment
              Assets:Broker  2.5 FUND {{1,205.00 CAD, 2023-12-31, "LOT,1"}}
              Assets:Bank

            2024-01-03 * "Exchange"
              Assets:Bank  -50 USD @@ 65 CAD
              Assets:Cash  65 CAD

            2024-01-04 * "Currency hints"
              Expenses:Food  4 CAD
              Expenses:Food  6 USD
              Assets:Cash  CAD
              Assets:Bank  USD

            2024-01-05 * "Café" "Épargne"
              Assets:Épargne  12.50 CAD
              Expenses:Café  -12.50 CAD
            """
        var parsed = Beancount.parse(Data(source.utf8), path: "ledger.beancount")
        LedgerBooking.finish(&parsed.document, checks: parsed.checks, method: parsed.booking)
        try check(parsed.document.notices.isEmpty, "Beancount syntax, price weight and currency hints")
        let trade = parsed.document.transactions.first
        try check(trade?.payee == #"A "Coffee"; B"# && trade?.tags == ["#trip", "^booking"], "quoted header and tags")
        try check(trade?.postings.first?.positions.first?.cost?.label == "LOT,1", "quoted lot label")
        try check(trade?.postings.last?.units?.number == -1205, "total cost and inferred amount")
        try check(parsed.document.transactions[2].postings.last?.units?.number == -6, "multi-currency inference")
        try check(parsed.document.transactions.last?.postings.first?.account == "Assets:Épargne", "Unicode posting account")
    }

    static let escapeExample = #"A \"Coffee\"; B"#

    static func filesAndReports() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let folder = workspace.appendingPathComponent("ledger", isDirectory: true)
        let imports = folder.appendingPathComponent("imports/2025", isDirectory: true)
        try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
        let root = folder.appendingPathComponent("ledger.beancount")
        let imported = imports.appendingPathComponent("bank.bean")
        let beyond = workspace.appendingPathComponent("outside.bean")
        let original = """
            option "operating_currency" "CAD"
            include "imports/**/*.bean"
            include "../outside.bean"
            include "external.bean"

            2024-01-01 open Assets:Cash
            2024-01-01 open Assets:Portfolio:FUND FUND "FIFO"
            2024-01-01 open Income:Work
            2024-01-01 open Expenses:Groceries
            2024-01-01 open Equity:Opening
            2025-01-01 pad Assets:Cash Equity:Opening
            2025-01-02 balance Assets:Cash 1000.00 CAD
            """
        try Data(original.utf8).write(to: root)
        let importText = """
            include "../../prices.beancount"

            2025-01-10 * "Payday"
              Assets:Cash  500 CAD
              Income:Work

            2025-01-17 * "Buy"
              Assets:Portfolio:FUND  4 FUND {100 CAD}
              Assets:Cash

            2025-02-04 * "Buy again"
              Assets:Portfolio:FUND  2 FUND {120 CAD}
              Assets:Cash

            2025-02-05 * "Sell"
              Assets:Portfolio:FUND  -5 FUND {} @ 130 CAD
              Assets:Cash  650 CAD
              Income:Gains

            2025-02-07 * "Market" "Milk; tea"
              receipt: "2025-02"
              Expenses:Groceries  (12.50 + 2) * 2 CAD ; retain this comment
              Assets:Cash

            2025-02-09 * "Foreign cash"
              Assets:Cash  30 EUR
              Equity:Opening  -30 EUR
              Assets:Cash  12 CHF
              Equity:Opening  -12 CHF
            """
        let importedBytes = Data([0xEF, 0xBB, 0xBF]) + Data(importText.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        try importedBytes.write(to: imported)
        try Data("""
            2025-01-20 price FUND 107 CAD
            2025-02-01 price USD 1.25 CAD
            2025-02-02 price EUR 2 USD
            2025-02-10 price FUND 150 CAD
            2025-03-15 price FUND 300 CAD
            """.utf8).write(to: folder.appendingPathComponent("prices.beancount"))
        try Data("include \"not-mine.bean\"".utf8).write(to: beyond)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("external.bean"), withDestinationURL: beyond)
        let document = try LedgerFiles.load(folder: folder)
        try check(document.files == ["ledger.beancount", "imports/2025/bank.bean", "prices.beancount"], "relative nested globs and include boundary")
        try check(document.notices.count == 2 && document.notices.allSatisfy { $0.message.contains("outside") }, "out-of-folder and symlink escape notices")
        try check(document.transactions.count == 7 && document.transactions.first?.flag == "P", "pad and balance fixture")
        let period = LedgerPeriod(start: LedgerDates.parse("2025-02-01"), end: LedgerDates.parse("2025-02-28")!)
        let cost = LedgerReports.make(document: document, period: period, mode: .cost, filter: "Assets:Portfolio")
        try check(cost.netIncome.values == ["CAD": 101], "net income, FIFO gains and time filter")
        try check(cost.netWorth.values == ["CAD": 1601, "EUR": 30, "CHF": 12], "cost basis plus prior balances")
        try check(cost.journal.flatMap(\.rows).count == 2, "journal account and date filters")
        try check(cost.sections[.assets]?.children.first(where: { $0.path == "Assets:Portfolio" })?.children.first?.totals.values == ["CAD": 120], "account tree keeps remaining costed lot")
        let market = LedgerReports.make(document: document, period: period, mode: .market, filter: nil)
        try check(market.netWorth.values == ["CAD": 1631, "EUR": 30, "CHF": 12], "market uses as-of price, not a future quote")
        try check(LedgerValueMode.allCases == [.cost, .market, .units, .cad, .usd], "value mode order matches Cost, Market, Units, CAD, USD")
        let units = LedgerReports.make(document: document, period: period, mode: .units, filter: "Assets:Portfolio")
        try check(units.netWorth.values == ["CAD": 1481, "EUR": 30, "CHF": 12, "FUND": 1], "units mode keeps native commodity and currency quantities")
        try check(units.account(at: "Assets:Portfolio:FUND")?.totals.values == ["FUND": 1] && units.comparison == nil, "units mode shows share count without cost/market valuation")
        try check(units.journal.flatMap(\.rows).compactMap(\.summary) == [
            LedgerAmount(number: -5, currency: "FUND"),
            LedgerAmount(number: 2, currency: "FUND")
        ], "units mode scoped register summarizes postings in native units")
        let cad = LedgerReports.make(document: document, period: period, mode: .cad, filter: nil)
        try check(cad.netWorth.values == ["CAD": 1706, "CHF": 12], "cross-currency rates and explicit unconverted currency")
        let usd = LedgerReports.make(document: document, period: period, mode: .usd, filter: nil)
        try check(usd.netWorth.values == ["USD": Decimal(string: "1364.8")!, "CHF": 12], "inverse rates")
        let january = LedgerPeriod(start: LedgerDates.parse("2025-01-01"), end: LedgerDates.parse("2025-01-31")!)
        let jan = LedgerReports.make(document: document, period: january, mode: .market, filter: nil)
        try check(jan.netWorth.values == ["CAD": 1528], "older chart uses older price")

        let acquisition = try require(document.transactions.first(where: { $0.narration == "Buy" })?.source, "acquisition source")
        try expectFailure("edit would invalidate a later lot reduction") {
            try LedgerFiles.save(.replace(source: acquisition, text: acquisition.text.replacingOccurrences(of: "4 FUND", with: "2 FUND")),
                                 in: folder, document: document)
        }
        let unchanged = try Data(contentsOf: imported)
        try check(unchanged == importedBytes, "invalid historical edit leaves included file unchanged")

        let source = try require(document.transactions.first(where: { $0.payee == "Market" })?.source, "transaction source")
        let edited = source.text.replacingOccurrences(of: "(12.50 + 2) * 2 CAD", with: "30 CAD")
        try LedgerFiles.save(.replace(source: source, text: edited), in: folder, document: document)
        let updatedBytes = try Data(contentsOf: imported)
        var expectedBytes = importedBytes
        expectedBytes.replaceSubrange(source.bytes, with: (edited.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n").utf8)
        try check(updatedBytes == expectedBytes, "source edit only replaces its transaction, preserving BOM, comments and CRLF")
        try expectFailure("stale edit") { try LedgerFiles.save(.replace(source: source, text: edited), in: folder, document: document) }
        let updated = try LedgerFiles.load(folder: folder)
        let changed = try require(updated.transactions.first(where: { $0.payee == "Market" }), "edited transaction")
        try check(changed.postings.first?.units?.number == 30, "read back edited included transaction")
        let append = """
            2025-02-15 * "Quick add"
              Expenses:Groceries  7.59 CAD
              Assets:Cash  -7.59 CAD
            """
        try LedgerFiles.save(.append(path: updated.root, text: append), in: folder, document: updated)
        let after = try Data(contentsOf: root)
        try check(after.starts(with: Data(original.utf8)) && after.suffix(Data(append.utf8).count + 1) == Data((append + "\n").utf8), "append preserves root bytes with no final newline")
        try expectFailure("unbalanced append") {
            try LedgerFiles.save(.append(path: updated.root, text: append.replacingOccurrences(of: "-7.59", with: "-7.39")), in: folder, document: updated)
        }
        try expectFailure("injected directive") {
            try LedgerFiles.save(.append(path: updated.root, text: append + "\ninclude \"outside.beancount\""), in: folder, document: updated)
        }
        let afterFailures = try Data(contentsOf: root)
        try check(afterFailures == after, "failed changes leave disk untouched")
        let reloaded = try LedgerFiles.load(folder: folder)
        try check(reloaded.transactions.contains { $0.narration == "Quick add" }, "append booked after reload")

        // Balance assertions: passing assertion, failing assertion (allowed), and invalid directive (rejected).
        let cashBeforeFeb16 = LedgerDraft.ledgerBalance(
            for: "Assets:Cash",
            currency: "CAD",
            before: LedgerDates.parse("2025-02-16")!,
            in: reloaded
        )
        let passingLine = try require(LedgerDraft.formatBalanceAssertion(
            date: LedgerDates.parse("2025-02-16")!,
            account: "Assets:Cash",
            quantity: LedgerDraft.formatQuantity(abs(cashBeforeFeb16), places: 2, decimalSeparator: "."),
            negative: cashBeforeFeb16 < 0,
            currency: "CAD",
            decimalSeparator: "."
        ), "formatted passing balance assertion")
        let afterPass = try LedgerFiles.save(.appendBalance(path: reloaded.root, text: passingLine), in: folder, document: reloaded)
        try check(afterPass.balanceAssertions.contains { $0.account == "Assets:Cash" && $0.passed },
                  "passing balance assertion saved and passes")

        let failingLine = try require(LedgerDraft.formatBalanceAssertion(
            date: LedgerDates.parse("2025-02-17")!,
            account: "Assets:Cash",
            quantity: "999999.00",
            negative: false,
            currency: "CAD",
            tolerance: "0.05",
            decimalSeparator: "."
        ), "formatted failing balance assertion with tolerance")
        try check(failingLine == "2025-02-17 balance Assets:Cash  999999.00 ~ 0.05 CAD",
                  "balance assertion with tolerance formats cleanly")
        let afterFail = try LedgerFiles.save(.appendBalance(path: afterPass.root, text: failingLine), in: folder, document: afterPass)
        try check(afterFail.balanceAssertions.contains { $0.account == "Assets:Cash" && !$0.passed && $0.tolerance == Decimal(string: "0.05") },
                  "failing balance assertion is still saved with mismatch recorded")

        try expectFailure("invalid balance directive") {
            try LedgerFiles.save(.appendBalance(path: afterFail.root, text: "2025-02-18 balance Assets:Cash  notanumber CAD"), in: folder, document: afterFail)
        }
        try expectFailure("non-balance directive rejected by appendBalance") {
            try LedgerFiles.save(.appendBalance(path: afterFail.root, text: "2025-02-18 * \"Sneaky\"\n  Expenses:Groceries  1 CAD\n  Assets:Cash  -1 CAD"), in: folder, document: afterFail)
        }
    }

    static func additionalFeatures() throws {
        let source = """
            option "operating_currency" "CAD"
            option "display_precision" "CAD:0.1"
            option "inferred_tolerance_default" "CAD:0.01"
            plugin "beancount.plugins.implicit_prices"
            plugin "plugins.auto_open_subaccounts" "Income:Dividends:Taxable"
            2024-01-01 custom "fava-option" "locale" "en_US"
            2024-01-01 custom "fava-option" "collapse-pattern" "Income:Dividends:[^:]*:*"
            2024-01-01 custom "fava-option" "collapse-pattern" "Equity:*"
            2024-01-01 custom "acb-account" "Assets:BrokerA"
            2024-01-01 custom "acb-account" "Assets:BrokerB"
            2024-01-01 open Income:Dividends:Taxable CAD
            2024-01-01 price USD 1.25 CAD
            2024-01-02 * "Purchase"
              Assets:BrokerA  10 FUND {100 CAD}
              Assets:Cash
            2024-02-01 custom "acb-residency" "Canada"
            2024-02-01 custom "acb-opening-value" "Assets:BrokerA" "FUND" 800 USD
              observed-quantity: 10.000
            2024-02-02 price USD 1.3 CAD
            2024-02-02 * "Purchase"
              Assets:BrokerB  10 FUND {120 USD}
              Assets:Cash
            2024-03-01 * "Sell" "Partial disposition"
              Assets:BrokerA  -5 FUND {} @ 200 CAD
              Assets:Cash  1000 CAD
              Income:Gains
            2024-03-02 * "Transfer"
              Assets:BrokerA  -3 FUND {100 CAD}
              Assets:BrokerB  3 FUND {100 CAD}
            2024-03-03 * "Return of capital"
              Income:ReturnOfCapital:Taxable:FUND  -40 CAD
              Assets:Cash
            2024-03-04 * "Grant"
              Assets:Unvested  10 SHOP.UNVEST
              Equity:Grants  -10 SHOP.UNVEST
            2024-03-04 price SHOP.UNVEST 0 CAD
            2024-03-05 price FUND 210 CAD
            2024-03-06 * "Round-off under configured tolerance"
              Expenses:Fees  1.20 CAD
              Assets:Cash  -1.19 CAD
            2024-03-06 * "Dividend"
              Income:Dividends:Taxable:FUND  -2.00 CAD
              Assets:Cash
            2024-03-07 * "Multiple currencies with one omitted posting"
              Assets:Small  4 CAD
              Assets:Small  3 USD
              Equity:OpeningBalances
            """
        var parsed = Beancount.parse(Data(source.utf8), path: "ledger.beancount")
        LedgerBooking.finish(&parsed.document, checks: parsed.checks)
        let document = parsed.document
        try check(document.notices.isEmpty, "supported plugins, zero quotes and configured tolerance")
        try check(document.accounts["Income:Dividends:Taxable:FUND"]?.opened == LedgerDates.parse("2024-01-01"), "auto-open subaccounts")
        try check(document.prices.contains { $0.implicit && $0.currency == "FUND" && $0.quote.number == 200 }, "implicit sale quote")
        try check(document.transactions.last?.postings.count == 4, "bare posting inferred for each currency")
        try check(document.transactions.first(where: { $0.payee == "Sell" })?.headline == "Sell • Partial disposition", "journal heading")
        try check(document.presentation.format.number(Decimal(string: "1.268")!, currency: "CAD", signed: true) == "+1.3", "ledger format with signed rounding")
        try check(LedgerAccountNames.short("Expenses:FoodAndDrinkOrDessert") == "Food and Drink or Dessert" &&
            LedgerAccountNames.short("Expenses:MadeByMisha") == "Made By Misha", "account name humanization")
        try check(LedgerAccountNames.short("Assets:1234RueExemple") == "1234 Rue Exemple" &&
            LedgerAccountNames.breadcrumb("Assets:1234RueExemple") == "Assets › 1234 Rue Exemple", "numeric address prefix")
        let period = LedgerPeriod(start: LedgerDates.parse("2024-03-01"), end: LedgerDates.parse("2024-03-31")!)
        var prices = LedgerPriceBook(prices: document.prices, operating: document.operatingCurrencies)
        for _ in 0..<3 {
            try check(prices.rate("SHOP.UNVEST", "CAD", on: period.end) == 0, "explicit zero survives cached conversion")
            try check(prices.rate("SHOP.UNVEST", "USD", on: period.end) == 0, "zero survives conversion through CAD")
            try check(prices.rate("CAD", "SHOP.UNVEST", on: period.end) == nil, "no reciprocal of zero")
        }
        let acb = LedgerACB.analyze(document, period: period, roots: document.acb.accountRoots, prices: &prices)
        try check(acb.issue == nil && acb.pools["FUND"]?.units == 15 && acb.pools["FUND"]?.basis == 1880, "pooled CAD cost with residency FX, transfer and ROC")
        try check(acb.realized.values["CAD"] == 360, "realized CAD gains use pooled basis")
        let market = LedgerReports.make(document: document, period: period, mode: .market, filter: nil, gainBasis: .acb)
        try check(market.comparison?.unrealized.values["CAD"] == 1270, "unrealized ACB gain")
        try check(market.defaultCollapsed.contains("Equity") && market.defaultCollapsed.contains("Income:Dividends:Taxable") &&
                  !market.defaultCollapsed.contains("Assets"), "Fava-style collapse pattern search and expanded defaults")
        try check(market.points.contains { ($0.income.values["CAD"] ?? 0) < 0 }, "income chart preserves credit signs")
        let cad = LedgerReports.make(document: document, period: period, mode: .cad, filter: nil)
        let assets = try require(cad.sections[.assets], "assets report")
        try check(assets.children.map(\.path) == assets.children.map(\.path).sorted(), "alphabetical accounts")
        try check(assets.children.first { $0.path == "Assets:Unvested" }?.totals.values == ["CAD": 0], "zero-valued position reports as CAD, not units")
        let lots = LedgerReports.make(document: document, period: period, mode: .market, filter: nil)
        try check(lots.comparison?.realized.values["CAD"] == 500, "realized FIFO gain uses disposed lot cost")

        func opening(with dust: String) -> LedgerACB {
            let resident = SampleLedger.load(Data("""
                2024-01-01 * "Purchase"
                  Assets:BrokerA  2 FUND {15 CAD}
                  Assets:Cash  -30 CAD
                2024-01-01 * "Small holding"
                  Assets:BrokerB  \(dust) FUND {0 CAD}
                  Equity:Opening  0 CAD
                2024-02-01 custom "acb-residency" "Canada"
                2024-02-01 custom "acb-opening-value" "Assets:BrokerA" "FUND" 42 CAD
                  observed-quantity: 2.000
                """.utf8))
            var quotes = LedgerPriceBook(prices: resident.prices, operating: [])
            return LedgerACB.analyze(resident, period: period, roots: ["Assets:BrokerA", "Assets:BrokerB"], prices: &quotes)
        }
        let reconstructed = opening(with: "0.000241")
        try check(reconstructed.issue == nil && reconstructed.pools["FUND"]?.basis == 42 &&
                  reconstructed.pools["FUND"]?.units == Decimal(string: "2.000241"), "residency retains units rounded to zero on the opening snapshot")
        try check(opening(with: "0.01").issue != nil, "ACB rejects material holdings without opening FMV")

        let fractionalLots = SampleLedger.load(Data("""
            2024-01-01 * "Total cost purchase"
              Assets:Broker  0.987654 FUND {{30.01 USD}}
              Assets:Cash  -30.01 USD
            2024-01-02 * "Sale using the exact Beancount lot rate"
              Assets:Broker  -0.5 FUND {30.38513487516883442987118971 USD, 2024-01-01} @ 40 USD
              Assets:Cash  20.00 USD
              Income:Gains
            """.utf8))
        try check(fractionalLots.notices.isEmpty && fractionalLots.transactions.count == 2,
                  "total-cost lots use Beancount's decimal context for later reductions")
        let split = SampleLedger.load(Data("""
            2024-01-01 * "Buy"
              Assets:Broker  10 FUND {100 CAD}
              Assets:Cash
            2024-01-02 * "Stock split"
              Assets:Broker  20 FUND {50 CAD}
              Assets:Broker  -10 FUND {}
            """.utf8))
        try check(split.notices.isEmpty && split.transactions.last?.postings.last?.positions.first?.cost?.rate.number == 100,
                  "split books reduction against pre-transaction inventory")

        var legs = [LedgerDraftPosting(account: "Expenses:Food", quantity: "4,50", currency: "CAD"),
                    LedgerDraftPosting(account: "Expenses:Tax", quantity: "0,50", currency: "CAD"),
                    LedgerDraftPosting(account: "Assets:Wallet", currency: "CAD", negative: true)]
        try check(LedgerDraft.fill(legs, decimalSeparator: ",")?.amount == -5, "form remainder for a split")
        try check(LedgerDraft.status(legs, decimalSeparator: ",") == .autoBalanced &&
                  LedgerDraft.status(legs, decimalSeparator: ",").canSave,
                  "single blank amount is savable via Beancount auto-balancing")
        let autoText = try require(LedgerDraft.formatTransaction(
            date: LedgerDates.parse("2026-12-14")!,
            payee: "Bakery",
            memo: "Lunch",
            tags: [],
            postings: legs,
            decimalSeparator: ","
        ), "formatted auto-balanced transaction")
        try check(autoText.hasSuffix("\n  Assets:Wallet"),
                  "auto-balanced leg omits amount and currency")
        let autoDoc = SampleLedger.load(Data("""
            2024-01-01 open Expenses:Food
            2024-01-01 open Expenses:Tax
            2024-01-01 open Assets:Wallet
            \(autoText)
            """.utf8))
        try check(autoDoc.notices.isEmpty &&
                  autoDoc.transactions.count == 1 &&
                  autoDoc.transactions[0].postings.last?.units == LedgerAmount(number: -5, currency: "CAD"),
                  "auto-balanced transaction books missing amount through Beancount interpolation")

        var annotatedBlank = legs
        annotatedBlank[2].annotation = "@ 1.25 CAD"
        try check(LedgerDraft.status(annotatedBlank, decimalSeparator: ",") == .invalid &&
                  LedgerDraft.formatTransaction(date: LedgerDates.parse("2026-12-14")!, payee: "", memo: "Bad", tags: [],
                                                postings: annotatedBlank, decimalSeparator: ",") == nil,
                  "blank posting with price/cost annotation is invalid")

        var twoBlanks = legs
        twoBlanks[1].quantity = ""
        try check(LedgerDraft.status(twoBlanks, decimalSeparator: ",") == .incomplete &&
                  LedgerDraft.formatTransaction(date: LedgerDates.parse("2026-12-14")!, payee: "", memo: "Bad", tags: [],
                                                postings: twoBlanks, decimalSeparator: ",") == nil,
                  "multiple blank amounts cannot be auto-balanced")

        var invalidOther = legs
        invalidOther[0].quantity = "abc"
        try check(LedgerDraft.status(invalidOther, decimalSeparator: ",") == .invalid,
                  "auto-balance still validates non-blank posting amounts")

        legs[2].quantity = "5"
        try check(LedgerDraft.status(legs, decimalSeparator: ",") == .balanced, "three-leg draft balances")
        legs[2].currency = "USD"
        try check(!LedgerDraft.status(legs, decimalSeparator: ",").canSave, "equal numbers in different currencies do not balance")
        legs[2].quantity = "4"
        legs[2].annotation = "@ 1.25 CAD"
        try check(LedgerDraft.status(legs, decimalSeparator: ",") == .balanced, "posting @ price balances by weight")
    }

    static func chartBuckets() throws {
        let document = SampleLedger.load(Data("""
            2023-12-15 * "Prior income"
              Assets:Cash  100 CAD
              Income:Work  -100 CAD
            2024-01-31 * "Income"
              Assets:Cash  20 CAD
              Income:Work  -20 CAD
            2024-02-01 * "Expense"
              Assets:Cash  -10 CAD
              Expenses:Food  10 CAD
            2024-02-29 * "Leap day expense"
              Assets:Cash  -5 CAD
              Expenses:Food  5 CAD
            2024-04-15 * "On the range end"
              Assets:Cash  30 CAD
              Income:Work  -30 CAD
            2024-04-16 * "Past the range end"
              Assets:Cash  -40 CAD
              Expenses:Food  40 CAD
            """.utf8))
        try check(document.notices.isEmpty, "chart fixture books without notices")
        let today = LedgerDates.parse("2024-04-15")!
        let custom = LedgerPeriod(start: LedgerDates.parse("2024-02-15"), end: today)
        func report(_ range: LedgerRange, today date: Date, custom period: LedgerPeriod? = nil) -> LedgerReport {
            let period = range.period(today: date, custom: period ?? custom)
            return LedgerReports.make(document: document, period: period, mode: .cad, filter: nil,
                                      chartCadence: range.chartCadence(for: period))
        }
        func dates(_ report: LedgerReport) -> [String] { report.points.map { LedgerDates.iso($0.date) } }

        let feb = report(.month, today: LedgerDates.parse("2024-02-15")!)
        try check(feb.chartCadence == .daily && feb.points.count == 29 && dates(feb).first == "2024-02-01" &&
                  dates(feb).last == "2024-02-29", "the month chart has one bucket per calendar day, including leap day")
        try check(feb.points.first?.expenses.values["CAD"] == 10 && feb.points[1].expenses.values.isEmpty &&
                  feb.points[1].netWorth.values["CAD"] == 110 && feb.netWorth.values["CAD"] == 105,
                  "daily buckets keep quiet dates, carry earlier balances, and include the last day")
        try check(report(.lastMonth, today: today).points.count == 31, "last month also uses daily buckets")
        let quarter = report(.quarter, today: today)
        try check(quarter.chartCadence == .daily && quarter.points.count == 92 && dates(quarter).first == "2024-01-15" &&
                  dates(quarter).last == "2024-04-15", "three-month charts include each calendar day through today")

        let year = report(.year, today: today)
        try check(year.chartCadence == .monthly && dates(year) == ["2024-01-31", "2024-02-29", "2024-03-31", "2024-04-15"],
                  "year-to-date uses calendar months, including empty months and the partial current month")
        try check(year.points[0].income.values["CAD"] == -20 && year.points[1].expenses.values["CAD"] == 15 &&
                  year.points[2].netWorth.values["CAD"] == 105 && year.points[3].income.values["CAD"] == -30 &&
                  year.netIncome.values["CAD"] == 35 && year.netWorth.values["CAD"] == 135,
                  "monthly flow uses the selected period while wealth includes earlier balances")
        try check(report(.year, today: LedgerDates.parse("2024-02-15")!).points.count == 2,
                  "This year stays monthly even early in the year")
        try check(dates(report(.all, today: today)) == ["2023-12-31"] + dates(year), "all time uses calendar months from the first transaction")
        let short = report(.custom, today: today)
        try check(short.chartCadence == .daily && dates(short).first == "2024-02-15", "short custom ranges use days")
        let long = report(.custom, today: today, custom: .init(start: LedgerDates.parse("2023-12-20"), end: today))
        try check(long.chartCadence == .monthly && dates(long) == ["2023-12-31"] + dates(year) &&
                  long.points.first?.income.values.isEmpty == true, "long custom ranges use months but exclude flow before the selected start")

        try check(LedgerPeriod.previousYears(firstDate: nil, today: today).isEmpty &&
                  LedgerPeriod.previousYears(firstDate: LedgerDates.parse("2024-01-01"), today: today).isEmpty &&
                  LedgerPeriod.previousYears(firstDate: LedgerDates.parse("2021-06-15"), today: today) == [2023, 2022, 2021],
                  "previousYears returns prior years descending and omits current/empty ranges")
        let year2023 = try require(LedgerPeriod.calendarYear(2023), "calendarYear constructs a full year")
        try check(year2023.start.map(LedgerDates.iso) == "2023-01-01" &&
                  LedgerDates.iso(year2023.end) == "2023-12-31" &&
                  year2023.exactCalendarYear == 2023 &&
                  LedgerRange.custom.chartCadence(for: year2023) == .monthly &&
                  custom.exactCalendarYear == nil &&
                  LedgerPeriod(start: nil, end: year2023.end).exactCalendarYear == nil,
                  "calendarYear and exactCalendarYear match full calendar years cleanly")
        let feb2024 = try require(LedgerPeriod.calendarMonth(containing: LedgerDates.parse("2024-02-15")!), "calendarMonth constructs a full leap month")
        try check(feb2024.start.map(LedgerDates.iso) == "2024-02-01" &&
                  LedgerDates.iso(feb2024.end) == "2024-02-29" &&
                  feb2024.exactCalendarMonth.map(LedgerDates.iso) == "2024-02-01" &&
                  LedgerRange.custom.chartCadence(for: feb2024) == .daily &&
                  year2023.exactCalendarMonth == nil &&
                  custom.exactCalendarMonth == nil &&
                  LedgerPeriod(start: nil, end: feb2024.end).exactCalendarMonth == nil,
                  "calendarMonth and exactCalendarMonth match full calendar months with daily cadence")
    }

    static func transactionEntry() throws {
        let document = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            2024-01-01 open Assets:Cash USD
            2024-01-01 open Expenses:Food:CoffeeShop
            2024-01-01 open Expenses:Office:CoffeeSupplies
            2024-01-01 open Expenses:Misc
            2024-01-01 open Expenses:Other
            2024-01-01 open Expenses:Past
            2024-01-03 close Expenses:Past
            2024-01-04 open Expenses:Future
            2024-01-01 * "CAFÉ RÍO" ""
              Expenses:Food:CoffeeShop  5 USD
              Assets:Cash  -5 USD
            2024-01-02 * "Café Río" "Coffee"
              Expenses:Food:CoffeeShop  6 USD
              Assets:Cash  -6 USD
            2024-01-03 * "Café Río Supplies" ""
              Expenses:Office:CoffeeSupplies  7 USD
              Assets:Cash  -7 USD
            2024-01-03 * "Narration is not a payee"
              Expenses:Office:CoffeeSupplies  1 USD
              Assets:Cash  -1 USD
            """.utf8))
        try check(document.notices.isEmpty, "entry search fixture books without notices")
        let day = LedgerDates.parse("2024-01-03")!
        let search = LedgerEntrySuggestions(document: document)
        try check(search.payeeMatches("") == ["Café Río Supplies", "Café Río"], "recent distinct payees use their latest spelling")
        try check(search.payeeMatches("  CAFE  rio ") == ["Café Río", "Café Río Supplies"], "exact payee before prefix; ignores case, accents and spacing")
        try check(search.payeeMatches("rio supp") == ["Café Río Supplies"] && search.payeeMatches("narration").isEmpty,
                  "payee search matches multiple words and ignores narration")
        try check(search.accountMatches("", on: day).count == LedgerEntrySuggestions.visibleLimit &&
                  search.accountMatches("", on: day).first == "Expenses:Office:CoffeeSupplies", "account suggestions are capped and prioritize recent postings")
        try check(search.accountMatches("coffee shop", on: day) == ["Expenses:Food:CoffeeShop"] &&
                  search.accountMatches("food coff", on: day) == ["Expenses:Food:CoffeeShop"] &&
                  search.accountMatches("expenses:office", on: day) == ["Expenses:Office:CoffeeSupplies"],
                  "account search matches leaf, path and breadcrumb terms")
        try check(search.accountMatches("past", on: day).isEmpty && search.accountMatches("future", on: day).isEmpty &&
                  search.accountMatches("future", on: LedgerDates.parse("2024-01-04")!) == ["Expenses:Future"],
                  "account search respects open and close dates")
        let general = LedgerDraft.initialPostings(in: document, context: nil, date: day)
        try check(general.count == 2 && general.allSatisfy { $0.account == nil && $0.currency == "CAD" },
                  "general entry never guesses accounts, even with recent expense and cash history")
        let fromAccount = LedgerDraft.initialPostings(in: document, context: "Assets:Cash", date: day)
        try check(fromAccount.first?.account == "Assets:Cash" && fromAccount.first?.currency == "USD" && fromAccount.last?.account == nil,
                  "entry from a specific open account keeps only that account")
        try check(LedgerDraft.initialPostings(in: document, context: "Expenses:Past", date: day).allSatisfy { $0.account == nil },
                  "a closed contextual account isn't preselected")

        // Tag normalization, suggestions, edit pre-population, metadata preservation, and round-trip formatting.
        try check(LedgerDraft.normalizeTag("vacation") == "#vacation" &&
                  LedgerDraft.normalizeTag("#trip-2026") == "#trip-2026" &&
                  LedgerDraft.normalizeTag("^inv_42") == "^inv_42" &&
                  LedgerDraft.normalizeTag("  ") == nil &&
                  LedgerDraft.normalizeTag("#") == nil &&
                  LedgerDraft.normalizeTag("bad tag") == nil &&
                  LedgerDraft.normalizeTag("bad;tag") == nil,
                  "tag normalization enforces valid Beancount tag/link syntax")

        let taggedDoc = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            2024-01-01 open Assets:Cash CAD,USD
            2024-01-01 open Expenses:Travel CAD
            2024-01-01 * "Airline" "Flight" #trip-2024 #work
              Expenses:Travel  500.00 CAD
              Assets:Cash  -500.00 CAD
            2024-02-01 ! "Hotel" "Stay" #trip-2026 ^receipt-9
              time: "18:30"
              Expenses:Travel  13.33 CAD
              Assets:Cash  -10 USD @ 1.3333 CAD
            """.utf8))
        try check(taggedDoc.notices.isEmpty, "tagged edit fixture books without notices")
        let tagSuggestions = LedgerEntrySuggestions(document: taggedDoc)
        try check(tagSuggestions.tagMatches("") == ["#trip-2026", "^receipt-9", "#trip-2024", "#work"],
                  "recent tags preserve recency order")
        try check(tagSuggestions.tagMatches("trip") == ["#trip-2026", "#trip-2024"] &&
                  tagSuggestions.tagMatches("#work") == ["#work"],
                  "tag search matches with or without leading #")

        let hotel = try require(taggedDoc.transactions.last, "hotel transaction")
        let draftPostings = LedgerDraft.postings(from: hotel, in: taggedDoc, decimalSeparator: ".")
        try check(draftPostings.count == 2 &&
                  draftPostings[0].account == "Expenses:Travel" && draftPostings[0].quantity == "13.33" && !draftPostings[0].negative &&
                  draftPostings[1].account == "Assets:Cash" && draftPostings[1].quantity == "10" && draftPostings[1].negative &&
                  draftPostings[1].currency == "USD" && draftPostings[1].annotation == "@ 1.3333 CAD",
                  "edit pre-population preserves precision, signs, currencies, and price annotations")
        try check(LedgerDraft.status(draftPostings, decimalSeparator: ".", booking: taggedDoc.booking) == .balanced,
                  "tolerance-balanced FX transaction stays savable in edit form")

        // Currency suggestions: fiat-first ordering, account recency, single-currency inference, search ranking, and custom normalization.
        let currencyDoc = SampleLedger.load(Data("""
            option "operating_currency" "CAD"
            2024-01-01 open Assets:USCard
            2024-01-01 open Assets:Brokerage
            2024-01-01 open Assets:Restricted VEQT,USD,CAD
            2024-01-01 open Expenses:Food
            2024-01-01 open Equity:Opening
            2024-01-01 price EUR 1.50 CAD
            2024-01-02 * "Cafe" "Lunch"
              Expenses:Food  12.00 USD
              Assets:USCard  -12.00 USD
            2024-01-03 * "Buy" "ETF"
              Assets:Brokerage  5 BNDX {50.00 USD}
              Assets:Brokerage  -250.00 USD
            2024-01-04 * "Buy" "Second ETF"
              Assets:Brokerage  2 AGG {100.00 USD}
              Assets:Brokerage  -200.00 USD
            """.utf8))
        try check(currencyDoc.notices.isEmpty, "currency suggestion fixture books cleanly")
        let currencySearch = LedgerEntrySuggestions(document: currencyDoc)
        let allChoices = currencySearch.currencyChoices(for: nil, preferred: "CAD")
        try check(allChoices == ["CAD", "EUR", "USD", "AGG", "BNDX", "VEQT"],
                  "currency choices place preferred currency first, then other fiat currencies, then commodities alphabetically")
        try check(currencySearch.currencyChoices(for: "Assets:Restricted", preferred: "CAD") == ["CAD", "USD", "VEQT"],
                  "restricted account choices only include declared currencies sorted fiat-first")
        try check(currencySearch.recentCurrencies(for: "Assets:Brokerage") == ["AGG", "USD", "BNDX"],
                  "account recent currencies order most recently posted currencies first")
        try check(currencySearch.inferredCurrency(for: "Assets:USCard", preferred: "CAD") == "USD" &&
                  currencySearch.inferredCurrency(for: "Assets:Brokerage", preferred: "CAD") == nil &&
                  currencySearch.inferredCurrency(for: "Assets:Restricted", preferred: "CAD") == "CAD",
                  "currency inference detects single-currency accounts without guessing on multi-currency accounts")
        let fromUSCard = LedgerDraft.initialPostings(in: currencyDoc, context: "Assets:USCard", date: day)
        try check(fromUSCard.allSatisfy { $0.currency == "USD" },
                  "new transaction from an unconstrained single-currency USD account defaults to USD")
        let fromBrokerage = LedgerDraft.initialPostings(in: currencyDoc, context: "Assets:Brokerage", date: day)
        try check(fromBrokerage.allSatisfy { $0.currency == "CAD" },
                  "new transaction from a multi-currency unconstrained account keeps operating currency")
        try check(LedgerEntrySuggestions.currencyMatches("us", in: allChoices) == ["USD"] &&
                  LedgerEntrySuggestions.currencyMatches("d", in: allChoices) == ["CAD", "USD", "BNDX"] &&
                  LedgerEntrySuggestions.currencyMatches("veqt", in: allChoices) == ["VEQT"],
                  "currency search ranks exact, prefix, then substring matches while keeping fiat-first order")
        try check(LedgerEntrySuggestions.normalizeCurrency("  nvda ") == "NVDA" &&
                  LedgerEntrySuggestions.normalizeCurrency("vgro.to") == "VGRO.TO" &&
                  LedgerEntrySuggestions.normalizeCurrency("123") == nil &&
                  LedgerEntrySuggestions.normalizeCurrency("bad code") == nil,
                  "custom currency normalization uppercases valid Beancount symbols and rejects invalid syntax")
        let meta = LedgerDraft.metadataLines(from: hotel.source)
        try check(meta == ["  time: \"18:30\""], "header metadata lines are preserved on edit")
        let formatted = try require(LedgerDraft.formatTransaction(
            date: hotel.date,
            flag: hotel.flag,
            payee: hotel.payee,
            memo: "Updated stay",
            tags: hotel.tags + ["reimbursable", "#trip-2026"],
            postings: draftPostings,
            metadataLines: meta,
            decimalSeparator: "."
        ), "formatted edit transaction")
        let reparsed = Beancount.parse(Data(formatted.utf8), path: "ledger.beancount")
        try check(reparsed.document.notices.isEmpty && reparsed.document.transactions.count == 1,
                  "formatted edited transaction parses cleanly")
        let edited = reparsed.document.transactions[0]
        try check(edited.flag == "!" && edited.payee == "Hotel" && edited.narration == "Updated stay" &&
                  edited.tags == ["#trip-2026", "^receipt-9", "#reimbursable"] &&
                  formatted.contains("  time: \"18:30\"\n"),
                  "edit round-trip preserves flag, metadata, deduplicates tags, and appends new tag")

        let duplicateToday = LedgerDates.parse("2026-12-14")!.addingTimeInterval(3600 * 14)
        let dup = LedgerDraft.duplicate(of: hotel, in: taggedDoc, today: duplicateToday, decimalSeparator: ".")
        try check(LedgerDates.iso(dup.date) == "2026-12-14" &&
                  dup.flag == "*" &&
                  dup.payee == "Hotel" &&
                  dup.memo == "Stay" &&
                  dup.tags == ["#trip-2026", "^receipt-9"] &&
                  dup.file == taggedDoc.root &&
                  dup.postings.count == 2 &&
                  dup.postings[0].account == "Expenses:Travel" && dup.postings[0].quantity == "13.33" &&
                  dup.postings[1].account == "Assets:Cash" && dup.postings[1].quantity == "10" &&
                  dup.postings[1].negative && dup.postings[1].annotation == "@ 1.3333 CAD",
                  "duplicate transaction defaults to today's start of day, clears flag, preserves fields and postings")
        let dupFormatted = try require(LedgerDraft.formatTransaction(
            date: dup.date,
            flag: dup.flag,
            payee: dup.payee,
            memo: dup.memo,
            tags: dup.tags,
            postings: dup.postings,
            decimalSeparator: "."
        ), "formatted duplicate transaction")
        let dupReparsed = Beancount.parse(Data(dupFormatted.utf8), path: dup.file)
        try check(dupReparsed.document.notices.isEmpty && dupReparsed.document.transactions.count == 1 &&
                  LedgerDates.iso(dupReparsed.document.transactions[0].date) == "2026-12-14" &&
                  dupReparsed.document.transactions[0].flag == "*" &&
                  !dupFormatted.contains("time:"),
                  "formatted duplicate parses cleanly with today's date and without stale source metadata")

        // Balance assertion formatting edge cases (comma decimal separator, negative zero, invalid account).
        let commaBal = LedgerDraft.formatBalanceAssertion(
            date: LedgerDates.parse("2026-03-01")!,
            account: "Liabilities:Card",
            quantity: "42,50",
            negative: true,
            currency: "CAD",
            decimalSeparator: ","
        )
        try check(commaBal == "2026-03-01 balance Liabilities:Card  -42.50 CAD", "comma decimal separator normalizes for balance assertion")
        let negZero = LedgerDraft.formatBalanceAssertion(
            date: LedgerDates.parse("2026-03-01")!,
            account: "Liabilities:Card",
            quantity: "0.00",
            negative: true,
            currency: "CAD",
            decimalSeparator: "."
        )
        try check(negZero == "2026-03-01 balance Liabilities:Card  0.00 CAD", "negative zero omits minus sign")
        try check(LedgerDraft.formatBalanceAssertion(
            date: LedgerDates.parse("2026-03-01")!,
            account: nil,
            quantity: "10.00",
            negative: false,
            currency: "CAD",
            decimalSeparator: "."
        ) == nil, "missing account is rejected")
    }

    @MainActor static func priceUpdates() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-prices-\(UUID().uuidString)")
        let suite = "LedgerPriceChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: workspace)
        }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let rootText = """
            option "operating_currency" "CAD"
            2000-01-01 custom "fava-option" "locale" "en_US"
            include "commodities.beancount"
            include "prices.beancount"

            2025-01-01 open Assets:Cash CAD,USD
            2025-01-01 open Assets:Broker VTI,VGRO,SHOP,SOLD,SHOP.UNVEST
            2025-01-01 open Equity:Opening

            2025-01-05 * "Funding"
              Assets:Cash  5000 CAD
              Assets:Cash  2000 USD
              Equity:Opening

            2025-01-10 * "Buy active holdings"
              Assets:Broker  10 VTI {250.00 USD}
              Assets:Broker  20 VGRO {35.00 CAD}
              Assets:Broker  5 SHOP {100.00 USD}
              Assets:Broker  10 SOLD {20.00 USD}
              Assets:Broker  10 SHOP.UNVEST {0 CAD}
              Equity:Opening

            2025-01-15 * "Sell all SOLD"
              Assets:Broker  -10 SOLD {20.00 USD} @ 25.00 USD
              Assets:Cash  250.00 USD
              Equity:Opening

            2026-11-29 * "Weekend coffee"
              Assets:Cash  -5 CAD
              Equity:Opening  5 CAD
            """
        let commoditiesText = """
            2020-01-01 commodity CAD
              price: "USD:yahoo/CADUSD=X"
            2020-01-01 commodity USD
              price: "CAD:yahoo/CAD=X"
            2020-01-01 commodity VTI
              price: "USD:yahoo/VTI"
            2020-01-01 commodity VGRO
              price: "CAD:beanprice.sources.yahoo/VGRO.TO"
            2020-01-01 commodity SHOP
              price: "CAD:yahoo/SHOP.TO"
              price: "USD:yahoo/SHOP"
            2020-01-01 commodity SOLD
              price: "USD:yahoo/SOLD"
            2020-01-01 commodity SHOP.UNVEST
              name: "Unvested"
            """
        let pricesText = """
            2025-01-01 price USD  1.4000 CAD
            2025-01-05 price USD  1.4010 CAD
            2025-01-10 price USD  1.4020 CAD
            2025-01-15 price USD  1.4030 CAD
            2020-01-01 price USD  1.3000 CAD
            2026-11-27 price VTI                                359.40 USD
            2026-11-27 price VGRO                                46.30 CAD
            2026-11-30 price SHOP                               141.78 USD
            2026-11-27 price USD  1.4247 CAD
            """
        try Data(rootText.utf8).write(to: workspace.appendingPathComponent("ledger.beancount"))
        try Data(commoditiesText.utf8).write(to: workspace.appendingPathComponent("commodities.beancount"))
        try Data(pricesText.utf8).write(to: workspace.appendingPathComponent("prices.beancount"))

        let document = try LedgerFiles.load(folder: workspace)
        try check(document.notices.isEmpty, "price update fixture books cleanly")
        try check(document.commodityPrices["SHOP"] == [.init(quoteCurrency: "USD", provider: "yahoo", ticker: "SHOP")],
                  "later price metadata line matches Beancount dict overwrite")
        try check(document.commodityPrices["VGRO"] == [.init(quoteCurrency: "CAD", provider: "yahoo", ticker: "VGRO.TO")],
                  "qualified beanprice yahoo module normalizes to yahoo")
        try check(Beancount.parsePriceSources("CAD:^yahoo/USDCAD=X").first == .init(quoteCurrency: "CAD", provider: "yahoo", ticker: "USDCAD=X", invert: true) &&
                  Beancount.parsePriceSources("USD:yahoo/^GSPC").first == .init(quoteCurrency: "USD", provider: "yahoo", ticker: "^GSPC", invert: false),
                  "invert prefix before source module vs Yahoo index ticker")

        let today = LedgerDates.parse("2026-11-30")!
        let plan = LedgerPriceUpdater.plan(for: document, today: today)
        try check(plan.targetFile == "prices.beancount", "selects prices.beancount")
        try check(plan.fetchBankOfCanadaUSDCAD, "enables Bank of Canada USD/CAD updates for CAD/USD ledger")
        try check(plan.yahooJobs.map(\.commodity) == ["VGRO", "VTI"],
                  "schedules only held, stale, non-USD/CAD yahoo commodities (skips SOLD, SHOP.UNVEST, up-to-date SHOP, CAD, USD)")

        // Mock Yahoo Finance + Bank of Canada HTTP responses.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let tsNov27 = Int(utc.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 14, minute: 30))!.timeIntervalSince1970)
        let tsNov30 = Int(utc.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 14, minute: 30))!.timeIntervalSince1970)
        let vtiJSON = Data("""
            {"chart":{"result":[{"meta":{"exchangeTimezoneName":"America/New_York","priceHint":2},"timestamp":[\(tsNov27),\(tsNov30)],"indicators":{"quote":[{"close":[359.40,361.2500001]}]}}]}}
            """.utf8)
        let vgroJSON = Data("""
            {"chart":{"result":[{"meta":{"exchangeTimezoneName":"America/Toronto","priceHint":2},"timestamp":[\(tsNov30)],"indicators":{"quote":[{"close":[46.80]}]}}]}}
            """.utf8)
        let bocJSON = Data("""
            {"observations":[{"d":"2026-11-27","FXUSDCAD":{"v":"1.4247"}},{"d":"2026-11-30","FXUSDCAD":{"v":"1.4305"}}]}
            """.utf8)

        let mockFetch: LedgerPriceUpdater.Fetch = { request in
            let url = request.url!.absoluteString
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("/VTI?") {
                // Simulate query1 timeout and query2 fallback succeeding on retry.
                if url.contains("query1.finance.yahoo.com") { throw URLError(.timedOut) }
                return (vtiJSON, ok)
            }
            if url.contains("/VGRO.TO?") { return (vgroJSON, ok) }
            if url.contains("bankofcanada.ca/valet/observations/FXUSDCAD") {
                if !url.contains("start_date=2026-11-15") { throw LedgerFileError("Unexpected BoC range: \(url)") }
                return (bocJSON, ok)
            }
            throw LedgerFileError("Unexpected URL: \(url)")
        }

        let result = await LedgerPriceUpdater.fetchUpdates(document: document, today: today, fetch: mockFetch)
        try check(result.attemptedNetwork && result.hadNetworkSuccess && !result.hadTransientFailure,
                  "reports full network success after retry fallback without transient failure")
        try check(result.lines == [
            "2026-11-30 price VGRO                                46.80 CAD",
            "2026-11-30 price VTI                                361.25 USD",
            "2026-11-29 price USD  1.4247 CAD  ; rate from 2026-11-27",
            "2026-11-30 price USD  1.4305 CAD"
        ], "emits aligned Yahoo prices and Bank of Canada USD/CAD rates including weekend prior-rate note; got: \(result.lines)")

        // Partial transient failure keeps successful lines but marks hadTransientFailure so daily gate retries.
        let partial = await LedgerPriceUpdater.fetchUpdates(document: document, today: today) { request in
            let url = request.url!.absoluteString
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("/VGRO.TO?") { return (vgroJSON, ok) }
            throw URLError(.timedOut)
        }
        try check(partial.hadNetworkSuccess && partial.hadTransientFailure && partial.lines.count == 1,
                  "partial transient failure preserves fetched prices while signaling retry")

        // Offline fetch reports failure without succeeding.
        let offline = await LedgerPriceUpdater.fetchUpdates(document: document, today: today) { _ in
            throw LedgerFileError("Offline")
        }
        try check(offline.attemptedNetwork && !offline.hadNetworkSuccess && offline.hadTransientFailure && offline.lines.isEmpty,
                  "offline fetch reports transient failure so daily gate can retry later")

        // Daily gate tracks per-folder calendar day.
        try check(LedgerPriceUpdater.shouldRun(for: workspace, today: today, defaults: defaults), "should run initially")
        LedgerPriceUpdater.markRan(for: workspace, today: today, defaults: defaults)
        try check(!LedgerPriceUpdater.shouldRun(for: workspace, today: today, defaults: defaults), "skips second run same day")
        try check(LedgerPriceUpdater.shouldRun(for: workspace, today: LedgerDates.adding(1, to: today), defaults: defaults), "runs again next day")

        // Coordinated append via LedgerStore updates prices.beancount and deduplicates live.
        let store = LedgerStore(defaults: defaults, operations: StoreChecks.operations(folder: workspace))
        await store.connect(workspace, remember: false)
        let revBefore = store.revision
        let applied = await store.applySilentPriceUpdate(path: result.targetFile, lines: result.lines, expectedSourceID: store.sourceID)
        try check(applied && store.revision == revBefore + 1, "silent price update appends and publishes new revision")
        let diskAfterFirst = try String(contentsOf: workspace.appendingPathComponent("prices.beancount"), encoding: .utf8)
        try check(diskAfterFirst.contains("2026-11-30 price VTI                                361.25 USD\n") &&
                  diskAfterFirst.contains("2026-11-29 price USD  1.4247 CAD  ; rate from 2026-11-27\n"),
                  "appended price directives persisted to prices.beancount")

        // Re-applying identical lines deduplicates cleanly without duplicating bytes.
        let revAfterFirst = store.revision
        let appliedAgain = await store.applySilentPriceUpdate(path: result.targetFile, lines: result.lines, expectedSourceID: store.sourceID)
        let diskAfterSecond = try String(contentsOf: workspace.appendingPathComponent("prices.beancount"), encoding: .utf8)
        try check(appliedAgain && diskAfterSecond == diskAfterFirst && store.revision == revAfterFirst,
                  "live deduplication prevents duplicate price lines")

        // Invalid price lines are rejected safely without modifying disk.
        let rejected = await store.applySilentPriceUpdate(path: result.targetFile, lines: ["not a price line"], expectedSourceID: store.sourceID)
        try check(!rejected && store.state == .ready && store.errorMessage == nil,
                  "invalid silent price update fails quietly without disturbing store state")
    }

    static func require<T>(_ value: T?, _ message: String, file: StaticString = #fileID, line: UInt = #line) throws -> T {
        guard let value else { throw LedgerFileError("Check failed (\(file):\(line)): \(message)") }
        return value
    }

    static func check(_ value: @autoclosure () -> Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) throws {
        guard value() else { throw LedgerFileError("Check failed (\(file):\(line)): \(message)") }
    }

    static func expectFailure(_ message: String, file: StaticString = #fileID, line: UInt = #line, _ work: () throws -> Void) throws {
        do { try work() } catch { return }
        try check(false, message, file: file, line: line)
    }
}
