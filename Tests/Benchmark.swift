import Foundation
import Darwin

/// Opt-in synthetic core benchmark. Never restore bookmarks or use UserDefaults.
@main
struct LupineBenchmark {
    private static let count = 20_000
    private static let accountCount = 55

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private static func elapsed(since start: UInt64) -> Double {
        Double(now() - start) / 1_000_000
    }

    private static func emit(_ run: String, _ metric: String, _ milliseconds: Double) {
        print("run=\(run) metric=\(metric) ms=\(String(format: "%.3f", milliseconds))")
    }

    private static func measure<T>(_ run: String, _ metric: String, _ operation: () throws -> T) rethrows -> T {
        let start = now()
        let result = try operation()
        emit(run, metric, elapsed(since: start))
        return result
    }

    // Both the pinned baseline (nonoptional) and the explicit-source store use this harness.
    private static func opened(_ document: LedgerDocument?) -> LedgerDocument {
        guard let document else { preconditionFailure("The synthetic ledger did not open") }
        return document
    }

    private static func check(_ document: LedgerDocument, transactions: Int = count) {
        precondition(document.transactions.count == transactions, "Unexpected transaction count")
        precondition(document.accounts.count == accountCount, "Unexpected account count")
        precondition(document.files.count == 16, "Unexpected include count")
        precondition(document.notices.isEmpty, "Fixture notices: \(document.notices)")
    }

    private static func rows(_ report: LedgerReport) -> Int {
        report.journal.reduce(0) { $0 + $1.rows.count }
    }

    /// Same transactions, include layout and accounts as the original assessment fixture.
    /// File generation and checksum are outside every measured interval.
    private static func fixture(in folder: URL) throws -> String {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("includes/years"),
                                                withIntermediateDirectories: true)
        let start = LedgerDates.parse("2011-01-01")!
        var root = """
        option "operating_currency" "CAD"
        option "operating_currency" "USD"
        2010-01-01 open Assets:CAD CAD
        2010-01-01 open Assets:USD USD
        2010-01-01 open Assets:Broker:FUND FUND
        2010-01-01 open Income:Work CAD
        2010-01-01 open Expenses:Fees CAD

        """
        for i in 0..<50 { root += "2010-01-01 open Expenses:Fixture:Category\(i) CAD,USD\n" }
        root += "include \"includes/index.beancount\"\n"
        var files = ["ledger.beancount": root, "includes/index.beancount": "include \"years/*.bean\"\n"]
        for batch in 0..<14 {
            var text = ""
            for i in (batch * 1500)..<min((batch + 1) * 1500, count) {
                let day = LedgerDates.iso(LedgerDates.adding(i / 4, to: start))
                let account = "Expenses:Fixture:Category\(i % 50)"
                text += "\(day) * \"Fixture Payee \(i % 170)\" \"Entry \(i)\"\n"
                if i % 250 == 0 {
                    text += "  Assets:Broker:FUND  2 FUND {10 CAD}\n  Assets:CAD  -20 CAD\n\n"
                    text += "\(day) price FUND 12 CAD\n\n"
                } else if i % 11 == 0 {
                    text += "  Assets:USD   10 USD @ 1.3 CAD\n  Assets:CAD  -13 CAD\n\n"
                } else if i % 9 == 0 {
                    text += "  Income:Work  -100 CAD\n  Assets:CAD   100 CAD\n\n"
                } else if i % 7 == 0 {
                    text += "  \(account)   8 CAD\n  Expenses:Fees   1 CAD\n  Assets:CAD  -9 CAD\n\n"
                } else if i % 5 == 0 {
                    text += "  \(account)   5 USD\n  Assets:USD  -5 USD\n\n"
                } else {
                    text += "  \(account)   10 CAD\n  Assets:CAD  -10 CAD\n\n"
                }
            }
            files["includes/years/\(2011 + batch).bean"] = text
        }
        // A stable, non-cryptographic fixture identity including every path and byte.
        var fingerprint: UInt64 = 14_695_981_039_346_656_037
        var byteCount = 0
        for path in files.keys.sorted() {
            let bytes = Data(files[path]!.utf8)
            byteCount += bytes.count
            for byte in Array(path.utf8) + [0] + Array(bytes) {
                fingerprint = (fingerprint ^ UInt64(byte)) &* 1_099_511_628_211
            }
            try bytes.write(to: folder.appendingPathComponent(path))
        }
        print("fixture=assessment-v1 transactions=\(count) files=16 accounts=\(accountCount) bytes=\(byteCount) fnv1a64=\(String(fingerprint, radix: 16))")
        return root
    }

    @MainActor
    private static func runLedger(run: String, path: String) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            preconditionFailure("Ledger path does not exist")
        }
        let target = URL(fileURLWithPath: path)
        let folder = isDirectory.boolValue ? target : target.deletingLastPathComponent()
        let rootPath = isDirectory.boolValue ? LedgerFiles.defaultRootName : target.lastPathComponent

        // Read-only: never restore bookmarks, never persist, and never call store.save.
        // Prints only aggregate counts and timings (no paths, accounts, payees, or amounts).
        let launchStart = now()
        let store = LedgerStore()
        let initMS = elapsed(since: launchStart)
        let connectStart = now()
        await store.connect(folder, rootPath: rootPath, remember: false)
        let connectMS = elapsed(since: connectStart)
        precondition(store.errorMessage == nil, "Connect failed")
        let loaded = opened(store.document)
        let end = loaded.transactions.map(\.date).max() ?? Date()
        let month = LedgerPeriod(start: LedgerDates.adding(-29, to: end), end: end)
        let all = LedgerPeriod(start: nil, end: end)

        let firstReportStart = now()
        let firstReport = LedgerReports.make(document: loaded, period: month, mode: .cost, filter: nil)
        let firstReportMS = elapsed(since: firstReportStart)
        let launchMS = elapsed(since: launchStart)
        print("mode=ledger files=\(loaded.files.count) transactions=\(loaded.transactions.count) accounts=\(loaded.accounts.count) prices=\(loaded.prices.count) notices=\(loaded.notices.count)")
        emit(run, "store_init_no_bookmark", initMS)
        emit(run, "store_connect_coordinated_load", connectMS)
        emit(run, "first_report_30d_cost", firstReportMS)
        emit(run, "launch_core_to_first_report", launchMS)

        let document = try measure(run, "coordinated_load_parse_booking") {
            try LedgerFiles.load(folder: folder, rootPath: rootPath)
        }
        let recent = measure(run, "report_30d_cost") {
            LedgerReports.make(document: document, period: month, mode: .cost, filter: nil)
        }
        let whole = measure(run, "report_all_cost") {
            LedgerReports.make(document: document, period: all, mode: .cost, filter: nil)
        }
        let market = measure(run, "report_all_market") {
            LedgerReports.make(document: document, period: all, mode: .market, filter: nil)
        }
        print("run=\(run) report_rows=\(rows(recent)),\(rows(whole)),\(rows(market))")

        let revisionBefore = store.revision
        let refreshStart = now()
        await store.refresh()
        let refreshMS = elapsed(since: refreshStart)
        precondition(store.errorMessage == nil, "Refresh failed")
        emit(run, "unchanged_store_refresh", refreshMS)
        print("run=\(run) unchanged_refresh_revision_delta=\(store.revision - revisionBefore)")
        let refreshed = measure(run, "report_after_unchanged_refresh_uncached") {
            LedgerReports.make(document: opened(store.document), period: month, mode: .cost, filter: nil)
        }
        precondition(rows(refreshed) == rows(firstReport))
    }

    @MainActor
    static func main() async throws {
        // Preserve phase output if a correctness guard aborts an optimized run.
        setbuf(stdout, nil)
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 3, args[1] == "--ledger" {
            try await runLedger(run: args[0], path: args[2])
            return
        }
        precondition(args.count == 1, "Run through scripts/benchmark-lupine.sh")
        let run = args[0]
        // No caller-supplied ledger path. Only this newly created, synthetic folder is opened.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ledger-benchmark-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try fixture(in: folder)
        let end = LedgerDates.adding((count - 1) / 4, to: LedgerDates.parse("2011-01-01")!)
        let month = LedgerPeriod(start: LedgerDates.adding(-29, to: end), end: end)
        let all = LedgerPeriod(start: nil, end: end)

        // No restore(): init has no bookmark access on the pinned baseline. connect(false)
        // bypasses bookmark creation/persistence. This measures core readiness, not UI paint.
        let launchStart = now()
        let store = LedgerStore()
        let initMS = elapsed(since: launchStart)
        let connectStart = now()
        await store.connect(folder, remember: false)
        let connectMS = elapsed(since: connectStart)
        precondition(store.errorMessage == nil, "Connect failed: \(store.errorMessage ?? "")")
        let firstReportStart = now()
        let firstReport = LedgerReports.make(document: opened(store.document), period: month, mode: .cost, filter: nil)
        let firstReportMS = elapsed(since: firstReportStart)
        let launchMS = elapsed(since: launchStart)
        check(opened(store.document))
        precondition(rows(firstReport) == 120)
        emit(run, "store_init_no_bookmark", initMS)
        emit(run, "store_connect_coordinated_load", connectMS)
        emit(run, "first_report_30d_cost", firstReportMS)
        emit(run, "launch_core_to_first_report", launchMS)

        let document = try measure(run, "coordinated_load_parse_booking") {
            try LedgerFiles.load(folder: folder)
        }
        check(document)
        let recent = measure(run, "report_30d_cost") {
            LedgerReports.make(document: document, period: month, mode: .cost, filter: nil)
        }
        let whole = measure(run, "report_all_cost") {
            LedgerReports.make(document: document, period: all, mode: .cost, filter: nil)
        }
        let scoped = measure(run, "report_all_market_scoped") {
            LedgerReports.make(document: document, period: all, mode: .market, filter: "Expenses:Fixture")
        }
        let scopedCount = document.transactions.filter { transaction in
            transaction.postings.contains { LedgerDocument.contains($0.account, in: "Expenses:Fixture") }
        }.count
        precondition(rows(recent) == 120 && rows(whole) == count && rows(scoped) == scopedCount)
        precondition(scoped.comparison?.issue == nil && scoped.comparison != nil)
        print("run=\(run) report_rows=\(rows(recent)),\(rows(whole)),\(rows(scoped)) market_unrealized=\(scoped.comparison!.unrealized.values)")

        let revisionBefore = store.revision
        let refreshStart = now()
        await store.refresh()
        let refreshMS = elapsed(since: refreshStart)
        precondition(store.errorMessage == nil)
        check(opened(store.document))
        emit(run, "unchanged_store_refresh", refreshMS)
        print("run=\(run) unchanged_refresh_revision_delta=\(store.revision - revisionBefore)")
        // Baseline recomputes this report; an integrated lifecycle coordinator may skip it.
        // Deliberately unconditional: this is the core report cost, not a cache-hit claim.
        let refreshed = measure(run, "report_after_unchanged_refresh_uncached") {
            LedgerReports.make(document: opened(store.document), period: month, mode: .cost, filter: nil)
        }
        precondition(rows(refreshed) == rows(firstReport) && refreshed.netWorth == firstReport.netWorth)

        let entry = "\(LedgerDates.iso(end)) * \"Benchmark Payee\" \"Save\"\n  Expenses:Fees  10 CAD\n  Assets:CAD  -10 CAD"
        let saveStart = now()
        try await store.save(.append(path: document.root, text: entry))
        emit(run, "validated_append_coordinated_write", elapsed(since: saveStart))
        check(opened(store.document), transactions: count + 1)
        let onDisk = try LedgerFiles.load(folder: folder)
        check(onDisk, transactions: count + 1)
        // Booking orders same-day entries by source line, not append order across files.
        precondition(onDisk.transactions.contains { $0.narration == "Save" && $0.source?.path == document.root })
        let expected = Data((root + "\n" + entry + "\n").utf8)
        let written = try Data(contentsOf: folder.appendingPathComponent(document.root))
        precondition(written == expected, "Append did not preserve the synthetic root bytes")
    }
}
