import Foundation

struct BudgetChecks {
    @MainActor static func run() async throws {
        try calculationAndRollover()
        try editorRewritingAndCoalescing()
        try wildcardAllocateFillRoundTrip()
        try realFolderAndOptimisticConcurrency()
        try await storeSampleAndDiskBudgetSaves()
    }

    static func check(_ value: @autoclosure () -> Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) throws {
        guard value() else { throw LedgerFileError("Budget check failed (\(file):\(line)): \(message)") }
    }

    static func calculationAndRollover() throws {
        let source = """
            option "operating_currency" "CAD"
            option "display_precision" "CAD:0.01"
            2026-01-01 open Assets:Chequing
            2026-01-01 open Assets:Savings
            2026-01-01 open Liabilities:Card
            2026-01-01 open Income:Salary
            2026-01-01 open Expenses:Taxes:Income
            2026-01-01 open Expenses:Food:Groceries
            2026-01-01 open Expenses:Food:Coffee
            2026-01-01 open Expenses:Food:Snacks
            2026-01-01 open Expenses:Housing:Rent
            2026-01-01 open Expenses:Travel
            2026-01-01 open Expenses:Misc:Fees
            2026-01-01 open Equity:Opening

            2026-05-01 * "Starting cash"
              Assets:Chequing  1000.00 CAD
              Liabilities:Card  -200.00 CAD
              Assets:Savings  5000.00 CAD
              Equity:Opening

            2026-06-01 price USD 1.40 CAD

            2026-06-01 custom "fava-extension" "fava_envelope" "{}"
            2026-06-01 custom "envelope" "start date" "2026-06"
            2026-06-01 custom "envelope" "months ahead" "1"
            2026-06-01 custom "envelope" "allow negative rollover" TRUE
            2026-06-01 custom "envelope" "budget account" "^Assets:Chequing$"
            2026-06-01 custom "envelope" "budget account" "^Liabilities:Card$"
            2026-06-01 custom "envelope" "ignore" "^Expenses:Taxes:.*$"
            2026-06-01 custom "envelope" "mapping" "^Expenses:Food:(Coffee|Snacks)$" Expenses:Food:Treats
            2026-06-01 custom "envelope" "allocate" Expenses:Food:Groceries 400.00 CAD
              repeat-until: "forever"
            2026-06-01 custom "envelope" "allocate" Expenses:Food:Treats 100.00 CAD
              repeat-until: "forever"
            2026-06-01 custom "envelope" "allocate" Expenses:Housing:Rent 1200.00 CAD
            2026-07-01 custom "envelope" "allocate" Expenses:Housing:Rent 1250.00 CAD
              repeat-until: "forever"
            2026-06-01 custom "envelope" "allocate fill" "^Expenses:Travel$"
              repeat-until: "2026-06"
            2026-07-01 custom "envelope" "allocate" Expenses:Travel 200.00 CAD
              repeat-until: "forever"
            2026-06-01 custom "envelope" "allocate fill" "^Expenses:Misc:.*$"
              repeat-until: "forever"

            2026-06-05 * "Payroll"
              Income:Salary  -3000.00 CAD
              Expenses:Taxes:Income  700.00 CAD
              Assets:Chequing  2300.00 CAD

            2026-06-10 * "Off-budget transfer ignored"
              Assets:Savings  -500.00 CAD
              Expenses:Food:Groceries  500.00 CAD

            2026-06-12 * "Market"
              Liabilities:Card  -450.00 CAD
              Expenses:Food:Groceries  450.00 CAD

            2026-06-14 * "Cafe"
              Liabilities:Card  -35.00 CAD
              Expenses:Food:Coffee  20.00 CAD
              Expenses:Food:Snacks  15.00 CAD

            2026-06-14 * "Shared dinner"
              Liabilities:Card  -120.00 CAD
              Expenses:Food:Groceries  40.00 CAD
              Expenses:Food:Coffee  80.00 CAD

            2026-06-15 * "Rent"
              Assets:Chequing  -1200.00 CAD
              Expenses:Housing:Rent  1200.00 CAD

            2026-06-20 * "US flight"
              Liabilities:Card  -140.00 CAD
              Expenses:Travel  100.00 USD @ 1.40 CAD

            2026-06-22 * "Bank fee"
              Assets:Chequing  -15.00 CAD
              Expenses:Misc:Fees  15.00 CAD

            2026-07-01 X "Scheduled rent"
              Assets:Chequing  -1250.00 CAD
              Expenses:Housing:Rent  1250.00 CAD
            """

        let doc = SampleLedger.load(Data(source.utf8))
        try check(doc.notices.isEmpty, "budget fixture parses without notices")
        let today = LedgerDates.parse("2026-07-15")!
        let report = LedgerBudget.build(document: doc, today: today)
        try check(report.isConfigured && report.errors.isEmpty, "budget report configured cleanly")
        try check(report.months.map(\.iso) == ["2026-06", "2026-07", "2026-08"], "months include start through next month")

        let jun = try LupineChecks.require(report.month(LedgerYearMonth(year: 2026, month: 6)), "June")
        // Starting balance (1000 - 200 = 800) + net payroll (3000 - 700 = 2300) = 3100
        try check(jun.income.values["CAD"] == 3100, "starting balance plus net income after ignored taxes")
        // Allocated: Groceries 400 + Treats 100 + Rent 1200 + Travel auto 140 + Fees auto 15 = 1855
        try check(jun.allocated.values["CAD"] == 1855, "June total allocated including Auto envelopes")
        try check(jun.toBeBudgeted.values["CAD"] == 1245, "June To Be Budgeted")

        let junGroceries = try LupineChecks.require(jun.envelope(for: "Expenses:Food:Groceries"), "June groceries")
        try check(junGroceries.activity.values["CAD"] == -490 && junGroceries.balance.values["CAD"] == -90,
                  "off-budget transaction ignored and overspend is negative")
        let sharedGroc = try LupineChecks.require(junGroceries.transactions.first { $0.transaction.narration == "Shared dinner" }, "shared dinner in groceries")
        try check(sharedGroc.amount.values["CAD"] == 40, "envelope transaction carries positive expense leg amount, not full transaction magnitude")
        let junTreats = try LupineChecks.require(jun.envelope(for: "Expenses:Food:Treats"), "June treats")
        try check(junTreats.activity.values["CAD"] == -115 && junTreats.balance.values["CAD"] == -15 &&
                  junTreats.mappedAccounts == ["Expenses:Food:Coffee", "Expenses:Food:Snacks"],
                  "mapping rolls Coffee and Snacks into Treats")
        let sharedTreats = try LupineChecks.require(junTreats.transactions.first { $0.transaction.narration == "Shared dinner" }, "shared dinner in treats")
        try check(sharedTreats.amount.values["CAD"] == 80, "mapped envelope transaction carries positive mapped leg amount")
        let junTravel = try LupineChecks.require(jun.envelope(for: "Expenses:Travel"), "June travel")
        try check(junTravel.isAuto && junTravel.allocated.values["CAD"] == 140 && junTravel.balance.values.isEmpty,
                  "Auto mode converts FX posting and fills balance to zero")

        let jul = try LupineChecks.require(report.month(LedgerYearMonth(year: 2026, month: 7)), "July")
        let julGroceries = try LupineChecks.require(jul.envelope(for: "Expenses:Food:Groceries"), "July groceries")
        try check(julGroceries.carryover.values["CAD"] == -90 && julGroceries.balance.values["CAD"] == 310,
                  "negative rollover carries -90 into July")
        let julRent = try LupineChecks.require(jul.envelope(for: "Expenses:Housing:Rent"), "July rent")
        try check(julRent.scheduledCount == 1 && julRent.allocated.values["CAD"] == 1250,
                  "scheduled X transaction tracked and rent updated")

        // Next month (Aug) defaults to match current month (Jul): fixed amounts + Auto mode preserved
        let aug = try LupineChecks.require(report.month(LedgerYearMonth(year: 2026, month: 8)), "August")
        let augGroceries = try LupineChecks.require(aug.envelope(for: "Expenses:Food:Groceries"), "August groceries")
        let augFees = try LupineChecks.require(aug.envelope(for: "Expenses:Misc:Fees"), "August fees")
        try check(augGroceries.allocated.values["CAD"] == 400 && !augGroceries.isAuto, "next month matches fixed allocation")
        try check(augFees.isAuto && augFees.balance.values.isEmpty, "next month stays in Auto mode")

        // Also test allow negative rollover FALSE
        let noNegSource = source.replacingOccurrences(of: "\"allow negative rollover\" TRUE", with: "\"allow negative rollover\" FALSE")
        let noNegReport = LedgerBudget.build(document: SampleLedger.load(Data(noNegSource.utf8)), today: today)
        let julNoNeg = try LupineChecks.require(noNegReport.month(LedgerYearMonth(year: 2026, month: 7))?.envelope(for: "Expenses:Food:Groceries"), "July no-neg")
        try check(julNoNeg.carryover.values.isEmpty && julNoNeg.balance.values["CAD"] == 400,
                  "disallowing negative rollover clips negative carryover to zero")
    }

    static func editorRewritingAndCoalescing() throws {
        let budgetsText = """
            ; Header comment
            2026-06-01 custom "envelope" "start date" "2026-06"
            2026-06-01 custom "envelope" "months ahead" "1"

            ; Rent
            2026-06-01 custom "envelope" "allocate" Expenses:Housing:Rent 1700.00 CAD
            2026-07-01 custom "envelope" "allocate" Expenses:Housing:Rent 1783.00 CAD
              repeat-until: "forever"

            ; Groceries
            2026-06-01 custom "envelope" "allocate" Expenses:Food:Groceries 700.00 CAD
              repeat-until: "forever"
            """
        let format = LedgerFormat(places: ["CAD": 2])
        let original = Data(budgetsText.utf8)

        // 1. Edit single past month (2026-09) in the middle of a repeat-until: forever rule
        let sepEdit = LedgerBudgetEdit(
            path: "budgets.beancount",
            account: "Expenses:Food:Groceries",
            month: LedgerYearMonth(year: 2026, month: 9),
            scope: .singleMonth,
            allocation: .fixed(.init(number: 750, currency: "CAD"))
        )
        let afterSep = try LedgerBudgetEditor.apply(sepEdit, to: original, format: format)
        let afterSepText = String(decoding: afterSep, as: UTF8.self)
        try check(afterSepText.contains("; Header comment") && afterSepText.contains("; Rent") && afterSepText.contains("; Groceries"),
                  "comments preserved verbatim")
        try check(afterSepText.contains("""
            2026-06-01 custom "envelope" "allocate" Expenses:Food:Groceries 700.00 CAD
              repeat-until: "2026-08"
            2026-09-01 custom "envelope" "allocate" Expenses:Food:Groceries 750.00 CAD
            2026-10-01 custom "envelope" "allocate" Expenses:Food:Groceries 700.00 CAD
              repeat-until: "forever"
            """), "single-month split in middle of repeat-until rule")

        // 2. Reverting 2026-09 back to 700.00 coalesces cleanly back to original bytes!
        let revertSep = LedgerBudgetEdit(
            path: "budgets.beancount",
            account: "Expenses:Food:Groceries",
            month: LedgerYearMonth(year: 2026, month: 9),
            scope: .singleMonth,
            allocation: .fixed(.init(number: 700, currency: "CAD"))
        )
        let reverted = try LedgerBudgetEditor.apply(revertSep, to: afterSep, format: format)
        try check(reverted == original, "reverting split coalesces back to identical original file")

        // 3. Edit current month ongoing (2026-11..forever) to Auto mode
        let novAuto = LedgerBudgetEdit(
            path: "budgets.beancount",
            account: "Expenses:Food:Groceries",
            month: LedgerYearMonth(year: 2026, month: 11),
            scope: .ongoing,
            allocation: .auto
        )
        let afterAuto = try LedgerBudgetEditor.apply(novAuto, to: original, format: format)
        let afterAutoText = String(decoding: afterAuto, as: UTF8.self)
        try check(afterAutoText.contains("""
            2026-06-01 custom "envelope" "allocate" Expenses:Food:Groceries 700.00 CAD
              repeat-until: "2026-10"
            2026-11-01 custom "envelope" "allocate fill" "^Expenses:Food:Groceries$"
              repeat-until: "forever"
            """), "ongoing switch to Auto mode truncates prior fixed rule and repeats forever")

        // 4. Adding a brand new envelope appends cleanly at EOF
        let newEnv = LedgerBudgetEdit(
            path: "budgets.beancount",
            account: "Expenses:Taxes:Property",
            month: LedgerYearMonth(year: 2026, month: 11),
            scope: .ongoing,
            allocation: .fixed(.init(number: 320, currency: "CAD"))
        )
        let afterNew = try LedgerBudgetEditor.apply(newEnv, to: original, format: format)
        let afterNewText = String(decoding: afterNew, as: UTF8.self)
        try check(afterNewText.hasSuffix("""
            2026-11-01 custom "envelope" "allocate" Expenses:Taxes:Property 320.00 CAD
              repeat-until: "forever"
            \n
            """.dropLast()), "new envelope appends cleanly at end of file")
    }

    static func wildcardAllocateFillRoundTrip() throws {
        let budgetsText = """
            2026-06-01 custom "envelope" "start date" "2026-06"
            2026-06-01 custom "envelope" "budget account" "^Assets:Chequing$"
            2026-06-01 custom "envelope" "allocate fill" "^Expenses:Cringes:.*$"
              repeat-until: "forever"
            """
        let format = LedgerFormat(places: ["CAD": 2])
        let original = Data(budgetsText.utf8)

        // Override Expenses:Cringes:Fees from wildcard Auto to Fixed 50 CAD starting 2026-11
        let overrideFees = LedgerBudgetEdit(
            path: "budgets.beancount",
            account: "Expenses:Cringes:Fees",
            month: LedgerYearMonth(year: 2026, month: 11),
            scope: .ongoing,
            allocation: .fixed(.init(number: 50, currency: "CAD"))
        )
        let edited = try LedgerBudgetEditor.apply(overrideFees, to: original, format: format)
        let editedText = String(decoding: edited, as: UTF8.self)
        try check(editedText.contains("^(?!Expenses:Cringes:Fees$)Expenses:Cringes:.*$"),
                  "wildcard allocate fill excludes overridden account via negative lookahead")
        try check(editedText.contains("2026-11-01 custom \"envelope\" \"allocate\" Expenses:Cringes:Fees 50.00 CAD"),
                  "overridden account receives explicit fixed allocation")

        // Verify zero budget errors when evaluated against transactions for both Fees and WorkExpenses
        let fullLedger = """
            option "operating_currency" "CAD"
            2026-01-01 open Assets:Chequing
            2026-01-01 open Expenses:Cringes:Fees
            2026-01-01 open Expenses:Cringes:WorkExpenses
            \(editedText)
            2026-11-05 * "Fee"
              Assets:Chequing  -12.00 CAD
              Expenses:Cringes:Fees  12.00 CAD
            2026-11-06 * "Work"
              Assets:Chequing  -80.00 CAD
              Expenses:Cringes:WorkExpenses  80.00 CAD
            """
        let doc = SampleLedger.load(Data(fullLedger.utf8))
        let report = LedgerBudget.build(document: doc, today: LedgerDates.parse("2026-11-29")!)
        try check(doc.notices.isEmpty && report.errors.isEmpty, "excluded wildcard evaluates with zero conflicts")
        let nov = try LupineChecks.require(report.month(LedgerYearMonth(year: 2026, month: 11)), "Nov")
        let fees = try LupineChecks.require(nov.envelope(for: "Expenses:Cringes:Fees"), "Fees")
        let work = try LupineChecks.require(nov.envelope(for: "Expenses:Cringes:WorkExpenses"), "Work")
        try check(!fees.isAuto && fees.allocated.values["CAD"] == 50 && fees.balance.values["CAD"] == 38,
                  "Fees uses fixed 50 CAD budget")
        try check(work.isAuto && work.allocated.values["CAD"] == 80 && work.balance.values.isEmpty,
                  "WorkExpenses stays Auto via negative-lookahead wildcard")

        // Switch Fees back to Auto starting 2026-11 -> restores original wildcard cleanly!
        let restoreAuto = LedgerBudgetEdit(
            path: "budgets.beancount",
            account: "Expenses:Cringes:Fees",
            month: LedgerYearMonth(year: 2026, month: 11),
            scope: .ongoing,
            allocation: .auto
        )
        let restored = try LedgerBudgetEditor.apply(restoreAuto, to: edited, format: format)
        try check(restored == original, "switching excluded account back to Auto restores original wildcard verbatim")
    }

    static func realFolderAndOptimisticConcurrency() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let folder = workspace.appendingPathComponent("ledger", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let rootText = """
            option "operating_currency" "CAD"
            include "budgets.beancount"
            2026-01-01 open Assets:Chequing
            2026-01-01 open Income:Salary
            2026-01-01 open Expenses:Food:Groceries
            2026-11-01 * "Pay"
              Assets:Chequing  3000.00 CAD
              Income:Salary  -3000.00 CAD
            2026-11-10 * "Store"
              Assets:Chequing  -250.00 CAD
              Expenses:Food:Groceries  250.00 CAD
            """
        let budgetsText = """
            2026-11-01 custom "envelope" "start date" "2026-11"
            2026-11-01 custom "envelope" "months ahead" "1"
            2026-11-01 custom "envelope" "budget account" "^Assets:Chequing$"
            2026-11-01 custom "envelope" "allocate" Expenses:Food:Groceries 600.00 CAD
              repeat-until: "forever"
            """
        try Data(rootText.utf8).write(to: folder.appendingPathComponent("ledger.beancount"))
        let budgetsURL = folder.appendingPathComponent("budgets.beancount")
        try Data(budgetsText.utf8).write(to: budgetsURL)

        let loaded = try LedgerFiles.loadComplete(folder: folder)
        let hash = try LupineChecks.require(loaded.fingerprint["budgets.beancount"], "budgets fingerprint")
        let edit = LedgerBudgetEdit(
            path: "budgets.beancount",
            account: "Expenses:Food:Groceries",
            month: LedgerYearMonth(year: 2026, month: 11),
            scope: .ongoing,
            allocation: .fixed(.init(number: 725, currency: "CAD"))
        )

        // Simulate external disk modification -> optimistic check rejects write
        try Data((budgetsText + "\n; external edit\n").utf8).write(to: budgetsURL)
        try LupineChecks.expectFailure("stale budget file hash rejected") {
            _ = try LedgerFiles.saveComplete(.editBudget(edit, expectedHash: hash), in: folder, document: loaded.document)
        }

        // Reload and save cleanly
        let refreshed = try LedgerFiles.loadComplete(folder: folder)
        let saved = try LedgerFiles.saveComplete(
            .editBudget(edit, expectedHash: refreshed.fingerprint["budgets.beancount"]),
            in: folder,
            document: refreshed.document
        )
        let report = LedgerBudget.build(document: saved.document, today: LedgerDates.parse("2026-11-29")!)
        let nov = try LupineChecks.require(report.month(LedgerYearMonth(year: 2026, month: 11)), "Nov")
        let dec = try LupineChecks.require(report.month(LedgerYearMonth(year: 2026, month: 12)), "Dec")
        try check(nov.envelope(for: "Expenses:Food:Groceries")?.allocated.values["CAD"] == 725, "saved Nov allocation")
        try check(dec.envelope(for: "Expenses:Food:Groceries")?.allocated.values["CAD"] == 725, "Dec defaults to match Nov")
        let onDisk = try String(contentsOf: budgetsURL, encoding: .utf8)
        try check(onDisk.contains("; external edit") && onDisk.contains("725.00 CAD"), "budgets.beancount updated in place")
    }

    @MainActor static func storeSampleAndDiskBudgetSaves() async throws {
        let suite = "BudgetChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = LedgerStore(defaults: defaults)
        await store.exploreSample()
        let doc = try LupineChecks.require(store.document, "sample loaded")
        let today = LedgerDates.calendar.startOfDay(for: .now)
        let report = LedgerBudget.build(document: doc, today: today)
        try check(report.isConfigured && report.errors.isEmpty, "sample ledger has valid envelope budget")
        let current = LedgerYearMonth(today)
        let path = try LupineChecks.require(report.budgetFile, "sample budget file")
        let edit = LedgerBudgetEdit(
            path: path,
            account: "Expenses:Food:Groceries",
            month: current,
            scope: .ongoing,
            allocation: .auto
        )
        try await store.save(.editBudget(edit))
        let updatedReport = LedgerBudget.build(document: store.document!, today: today)
        try check(updatedReport.month(current)?.envelope(for: "Expenses:Food:Groceries")?.isAuto == true,
                  "sample budget edit switches Groceries to Auto")
        try check(updatedReport.month(current.next)?.envelope(for: "Expenses:Food:Groceries")?.isAuto == true,
                  "next month in sample matches Auto mode")

        let emptyDoc = Beancount.parse(Data("2025-01-01 open Assets:Cash\n".utf8), path: "main.beancount").document
        try check(!emptyDoc.budget.hasEnvelopeDirectives && !emptyDoc.budget.isConfigured,
                  "ledger without envelope directives hides budget tab")

        let extOnlyDoc = Beancount.parse(Data("2025-01-01 custom \"fava-extension\" \"fava_envelope\" \"{}\"\n".utf8), path: "main.beancount").document
        try check(!extOnlyDoc.budget.hasEnvelopeDirectives && extOnlyDoc.budget.isConfigured,
                  "fava_envelope extension without envelope directives still hides budget tab")

        try check(doc.budget.hasEnvelopeDirectives, "sample ledger with envelope directives shows budget tab")
    }
}
