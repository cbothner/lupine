import CoreGraphics
import CoreText
import Foundation

enum ImportChecks {
    @MainActor static func run() async throws {
        try parseImportOptionsAndMetadata()
        try stageWorkspaceAndRejectEscape()
        try endToEndCSVImportEditAndBatchSave()
        try deleteExistingTransaction()
        try endToEndPDFImportersWithPDFKit()
        try inboxURLAndStaging()
    }

    private static func check(_ value: @autoclosure () -> Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) throws {
        try LupineChecks.check(value(), message, file: file, line: line)
    }

    private static func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lupine-import-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func parseImportOptionsAndMetadata() throws {
        let source = """
            option "operating_currency" "CAD"
            2000-01-01 custom "fava-option" "import_config" "import/import.py"
            2000-01-01 custom "fava-option" "import_dirs" "docs:inbox"

            2020-01-01 open Assets:Bank CAD
            2020-01-01 open Expenses:Food CAD

            2026-01-10 note Assets:Bank "Account migrated"

            2026-01-15 * "Cafe" "Morning coffee"
              notes: "With Oat Milk"
              Assets:Bank  -5.50 CAD
                source_desc: "CAFE MONTREAL QC"
                date: 2026-01-14
              Expenses:Food  5.50 CAD
            """
        var parsed = Beancount.parse(Data(source.utf8), path: "ledger.beancount")
        LedgerBooking.finish(&parsed.document, checks: parsed.checks, method: parsed.booking)
        let doc = parsed.document
        try check(doc.notices.isEmpty, "no notices when parsing import options and metadata")
        try check(doc.importSettings.importConfig == "import/import.py", "parsed fava import_config")
        try check(doc.importSettings.importDirs == ["docs", "inbox"], "parsed colon-separated import_dirs")
        try check(doc.notes.count == 1 && doc.notes[0].comment == "Account migrated", "parsed note directive")
        try check(doc.transactions.count == 1, "parsed transaction")
        try check(doc.transactions[0].meta["notes"] == "With Oat Milk", "parsed transaction metadata")
        try check(doc.transactions[0].postings[0].meta["source_desc"] == "CAFE MONTREAL QC", "parsed posting metadata")
        try check(doc.transactions[0].postings[0].meta["date"] == "2026-01-14", "parsed posting date metadata")
    }

    private static func stageWorkspaceAndRejectEscape() throws {
        let folder = try makeTempDir("stage")
        defer { try? FileManager.default.removeItem(at: folder) }

        let importDir = folder.appendingPathComponent("import/importers", isDirectory: true)
        let cacheDir = folder.appendingPathComponent("import/__pycache__", isDirectory: true)
        try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        try Data("CONFIG = []\n".utf8).write(to: folder.appendingPathComponent("import/import.py"))
        try Data("{\"name\": \"Test\"}\n".utf8).write(to: importDir.appendingPathComponent("payees.json"))
        try Data("junk".utf8).write(to: cacheDir.appendingPathComponent("import.cpython-313.pyc"))

        let staged = try LedgerFiles.stageImportWorkspace(folder: folder, configRelativePath: "import/import.py")
        defer { staged.cleanup() }

        try check(FileManager.default.fileExists(atPath: staged.configURL.path), "staged config script exists")
        try check(
            FileManager.default.fileExists(atPath: staged.rootURL.appendingPathComponent("import/importers/payees.json").path),
            "staged sibling data file exists"
        )
        try check(
            !FileManager.default.fileExists(atPath: staged.rootURL.appendingPathComponent("import/__pycache__").path),
            "skipped __pycache__ directory"
        )

        var rejectedEscape = false
        do {
            _ = try LedgerFiles.stageImportWorkspace(folder: folder, configRelativePath: "../outside.py")
        } catch {
            rejectedEscape = true
        }
        try check(rejectedEscape, "rejected import_config outside ledger folder")

        // Subfolder rootPath resolves import_config and import_dirs relative to the root file's directory.
        let nestedRootDir = folder.appendingPathComponent("ledgers", isDirectory: true)
        let nestedImportDir = nestedRootDir.appendingPathComponent("import", isDirectory: true)
        let nestedDocsDir = nestedRootDir.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedImportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedDocsDir, withIntermediateDirectories: true)
        try Data("CONFIG = []\n".utf8).write(to: nestedImportDir.appendingPathComponent("import.py"))
        try Data("date,desc,amt\n".utf8).write(to: nestedDocsDir.appendingPathComponent("bank.csv"))
        let nestedStaged = try LedgerFiles.stageImportWorkspace(
            folder: folder,
            configRelativePath: "import/import.py",
            rootPath: "ledgers/main.beancount"
        )
        defer { nestedStaged.cleanup() }
        try check(nestedStaged.configURL.path.hasSuffix("ledgers/import/import.py"), "staged nested config relative to rootPath")
        let nestedDocs = try LedgerFiles.listImportDirFiles(
            folder: folder,
            importDirs: ["docs"],
            rootPath: "ledgers/main.beancount"
        )
        try check(nestedDocs.count == 1 && nestedDocs[0].relativePath == "ledgers/docs/bank.csv", "listed import_dirs relative to rootPath")
    }

    private static func endToEndCSVImportEditAndBatchSave() throws {
        let folder = try makeTempDir("csv")
        defer { try? FileManager.default.removeItem(at: folder) }

        let ledgerText = """
            option "operating_currency" "CAD"
            2000-01-01 custom "fava-option" "import_config" "import/import.py"
            2000-01-01 custom "fava-option" "import_dirs" "docs"

            2020-01-01 open Assets:Bank CAD
            2020-01-01 open Expenses:Food CAD
            2020-01-01 open Expenses:Transport CAD
            2020-01-01 open Expenses:FIXME CAD

            2026-11-01 * "Cafe Local"
              Assets:Bank  -12.50 CAD
              Expenses:Food  12.50 CAD

            2026-11-02 * "Payroll Deposit"
              Assets:Bank  2500.00 CAD
              Expenses:Transport  -2500.00 CAD
            """
        try Data(ledgerText.utf8).write(to: folder.appendingPathComponent("ledger.beancount"))

        let impDir = folder.appendingPathComponent("import/importers", isDirectory: true)
        try FileManager.default.createDirectory(at: impDir, withIntermediateDirectories: true)

        let helperPy = """
            import csv
            from datetime import date
            from decimal import Decimal
            import beangulp
            from beangulp.extract import DUPLICATE
            from beancount.core import amount, data

            class DemoBankImporter(beangulp.Importer):
                def identify(self, filepath):
                    if not filepath.lower().endswith(".csv"):
                        return False
                    with open(filepath, encoding="utf-8") as f:
                        return f.readline().strip() == "date,merchant,amount,note"

                def account(self, filepath):
                    return "Assets:Bank"

                def extract(self, filepath, existing):
                    entries = []
                    with open(filepath, newline="", encoding="utf-8") as f:
                        for i, row in enumerate(csv.DictReader(f), start=2):
                            d = date.fromisoformat(row["date"])
                            amt = Decimal(row["amount"])
                            meta = data.new_metadata(filepath, i)
                            if row["note"]:
                                meta["notes"] = row["note"]
                            counterpart = "Expenses:Food" if row["merchant"] == "Cafe Local" else "Expenses:FIXME"
                            entries.append(data.Transaction(
                                meta, d, "*", None, row["merchant"],
                                data.EMPTY_SET, data.EMPTY_SET,
                                [
                                    data.Posting("Assets:Bank", amount.Amount(amt, "CAD"), None, None, None, None),
                                    data.Posting(counterpart, amount.Amount(-amt, "CAD"), None, None, None, None),
                                ],
                            ))
                    return entries

                def deduplicate(self, entries, existing):
                    # Exercise default beangulp.Importer.deduplicate AND custom DUPLICATE marking
                    super().deduplicate(entries, existing)
                    for entry in entries:
                        if DUPLICATE not in entry.meta and entry.narration == "Payroll":
                            for target in existing:
                                if isinstance(target, data.Transaction) and target.date == entry.date:
                                    entry.meta[DUPLICATE] = target
                                    break
            """
        let configPy = """
            import sys
            from pathlib import Path
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            from importers.demo_bank import DemoBankImporter

            CONFIG = [DemoBankImporter()]
            """
        try Data("".utf8).write(to: impDir.appendingPathComponent("__init__.py"))
        try Data(helperPy.utf8).write(to: impDir.appendingPathComponent("demo_bank.py"))
        try Data(configPy.utf8).write(to: folder.appendingPathComponent("import/import.py"))

        let docsDir = folder.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        let csvContent = """
            date,merchant,amount,note
            2026-11-01,Cafe Local,-12.50,
            2026-11-02,Payroll,2500.00,
            2026-11-03,Metro Pass,-97.00,Monthly pass
            """
        try Data(csvContent.utf8).write(to: docsDir.appendingPathComponent("statement.csv"))

        let document = try LedgerFiles.load(folder: folder)
        let listed = try LedgerFiles.listImportDirFiles(folder: folder, importDirs: document.importSettings.importDirs)
        try check(listed.count == 1 && listed[0].name == "statement.csv", "listed statement in import_dirs")

        let copied = try LedgerFiles.copyCoordinatedImportFile(relativePath: listed[0].relativePath, in: folder)
        let pending = PendingImportFile(
            id: UUID(),
            fileURL: copied,
            displayName: copied.lastPathComponent,
            stagingDirectory: copied.deletingLastPathComponent()
        )
        defer { pending.cleanup() }

        let extracted = try LedgerImportEngine.extract(file: pending, folder: folder, document: document)
        try check(extracted.errorMessage == nil, "extraction succeeded without error: \(extracted.errorMessage ?? "")")
        try check(extracted.selectedImporter == "importers.demo_bank.DemoBankImporter", "matched DemoBankImporter")
        try check(extracted.items.count == 3, "extracted 3 transactions")

        let dupDefault = extracted.items[0]
        let dupCustom = extracted.items[1]
        var newItem = extracted.items[2]
        try check(dupDefault.isDuplicate && !dupDefault.isAccepted, "default beangulp deduplicator flagged first row")
        try check(dupDefault.duplicateOf?.date == "2026-11-01", "duplicate match points to existing ledger entry")
        try check(dupCustom.isDuplicate && !dupCustom.isAccepted, "custom deduplicator flagged second row")
        try check(dupCustom.duplicateOf?.date == "2026-11-02", "custom duplicate match points to existing entry")
        try check(!newItem.isDuplicate && newItem.isAccepted, "third row is new and accepted by default")
        try check(newItem.needsAccountReview(in: document), "Expenses:FIXME flagged for account review")
        try check(newItem.metaDisplay.first?.key == "notes" && newItem.metaDisplay.first?.value == "Monthly pass", "preserved notes metadata")

        // Edit payee, memo, and replace Expenses:FIXME with Expenses:Transport
        newItem.payee = "STM"
        newItem.narration = "Metro Pass"
        newItem.postings[1].account = "Expenses:Transport"
        try check(!newItem.needsAccountReview(in: document), "cleared FIXME warning after categorizing")
        try check(newItem.validationStatus(in: document, decimalSeparator: ".") == .valid, "edited entry balances cleanly")

        guard let formatted = newItem.formattedBeancount(decimalSeparator: ".") else {
            throw LedgerFileError("Failed to format edited entry")
        }
        try check(formatted.contains("\"STM\" \"Metro Pass\""), "formatted payee and narration")
        try check(formatted.contains("notes: \"Monthly pass\""), "preserved metadata line on format")

        let updatedDoc = try LedgerFiles.save(.appendEntries(path: "ledger.beancount", entries: [formatted]), in: folder, document: document)
        try check(updatedDoc.notices.isEmpty, "saved imported entry with zero notices")
        try check(updatedDoc.transactions.count == 3, "ledger now contains 3 transactions")
        try check(updatedDoc.transactions.last?.payee == "STM", "appended transaction persisted")
    }

    private static func deleteExistingTransaction() throws {
        let folder = try makeTempDir("delete")
        defer { try? FileManager.default.removeItem(at: folder) }

        let ledgerText = """
            2020-01-01 open Assets:Bank CAD
            2020-01-01 open Expenses:Food CAD

            2026-11-01 * "First"
              Assets:Bank  -10.00 CAD
              Expenses:Food  10.00 CAD

            2026-11-02 * "Duplicate"
              Assets:Bank  -10.00 CAD
              Expenses:Food  10.00 CAD

            2026-11-03 * "Third"
              Assets:Bank  -20.00 CAD
              Expenses:Food  20.00 CAD
            """
        let ledgerURL = folder.appendingPathComponent("ledger.beancount")
        try Data((ledgerText + "\n").utf8).write(to: ledgerURL)

        let doc = try LedgerFiles.load(folder: folder)
        try check(doc.transactions.count == 3, "loaded 3 transactions before delete")
        guard let middleSource = doc.transactions[1].source else {
            throw LedgerFileError("Missing source for middle transaction")
        }

        let afterMiddle = try LedgerFiles.save(.delete(source: middleSource), in: folder, document: doc)
        try check(afterMiddle.notices.isEmpty, "delete succeeded with zero notices")
        try check(afterMiddle.transactions.map(\.narration) == ["First", "Third"], "middle transaction removed")
        let diskAfterMiddle = try String(contentsOf: ledgerURL, encoding: .utf8)
        try check(!diskAfterMiddle.contains("\n\n\n"), "deleting middle transaction did not leave triple newlines")

        // Stale source must be rejected safely.
        var rejectedStale = false
        do {
            _ = try LedgerFiles.save(.delete(source: middleSource), in: folder, document: afterMiddle)
        } catch {
            rejectedStale = true
        }
        try check(rejectedStale, "rejected deleting stale transaction source")

        // Deleting the final transaction trims its leading blank separator line too.
        guard let lastSource = afterMiddle.transactions.last?.source else {
            throw LedgerFileError("Missing source for last transaction")
        }
        let afterLast = try LedgerFiles.save(.delete(source: lastSource), in: folder, document: afterMiddle)
        try check(afterLast.transactions.map(\.narration) == ["First"], "last transaction removed")
        let diskAfterLast = try String(contentsOf: ledgerURL, encoding: .utf8)
        try check(!diskAfterLast.hasSuffix("\n\n"), "deleting last transaction did not leave trailing blank line")
    }

    private static func endToEndPDFImportersWithPDFKit() throws {
        let folder = try makeTempDir("pdf")
        defer { try? FileManager.default.removeItem(at: folder) }

        let ledgerText = """
            option "operating_currency" "USD"
            2000-01-01 custom "fava-option" "import_config" "import/import.py"
            2020-01-01 open Assets:Broker USD,SHOP
            2020-01-01 open Income:Dividends USD
            2020-01-01 open Expenses:Rounding USD
            """
        try Data(ledgerText.utf8).write(to: folder.appendingPathComponent("ledger.beancount"))

        let impDir = folder.appendingPathComponent("import", isDirectory: true)
        try FileManager.default.createDirectory(at: impDir, withIntermediateDirectories: true)

        let configPy = """
            import re
            import shutil
            import subprocess
            from datetime import date
            from decimal import Decimal
            import pdfplumber
            import beangulp
            from beancount.core import amount, data

            class LayoutPdfImporter(beangulp.Importer):
                def identify(self, filepath):
                    if not filepath.lower().endswith(".pdf"):
                        return False
                    cmd = shutil.which("pdftotext")
                    if not cmd:
                        return False
                    out = subprocess.run([cmd, "-layout", filepath, "-"], check=True, capture_output=True, text=True).stdout
                    return "ACME BROKER STATEMENT" in out and "Qualified Dividend" in out

                def account(self, filepath):
                    return "Assets:Broker"

                def extract(self, filepath, existing):
                    cmd = shutil.which("pdftotext")
                    out = subprocess.run([cmd, "-layout", filepath, "-"], check=True, capture_output=True, text=True).stdout
                    m = re.search(r"(\\d{4}-\\d{2}-\\d{2})\\s+Qualified Dividend\\s+\\$(\\d+\\.\\d{2})", out)
                    assert m, f"Could not match dividend row in: {out!r}"
                    val = Decimal(m.group(2))
                    return [
                        data.Transaction(
                            data.new_metadata(filepath, 1),
                            date.fromisoformat(m.group(1)),
                            "*", None, "ACME Dividend",
                            data.EMPTY_SET, data.EMPTY_SET,
                            [
                                data.Posting("Assets:Broker", amount.Amount(val, "USD"), None, None, None, None),
                                data.Posting("Income:Dividends", None, None, None, None, None),
                            ],
                        )
                    ]

            class PlumberPdfImporter(beangulp.Importer):
                def identify(self, filepath):
                    if not filepath.lower().endswith(".pdf"):
                        return False
                    with pdfplumber.open(filepath) as pdf:
                        text = "\\n".join(p.extract_text(x_tolerance=3, y_tolerance=3) or "" for p in pdf.pages)
                    return "RSU RELEASE NOTICE" in text

                def account(self, filepath):
                    return "Assets:Broker"

                def extract(self, filepath, existing):
                    with pdfplumber.open(filepath) as pdf:
                        text = "\\n".join(p.extract_text(x_tolerance=3, y_tolerance=3) or "" for p in pdf.pages)
                    m = re.search(r"Release Value:\\s*\\$(\\d+\\.\\d{2})\\s*USD", text)
                    assert m, f"Missing release value in: {text!r}"
                    val = Decimal(m.group(1))
                    return [
                        data.Transaction(
                            data.new_metadata(filepath, 1),
                            date(2026, 5, 15),
                            "*", None, "RSU Vest",
                            data.EMPTY_SET, data.EMPTY_SET,
                            [
                                data.Posting("Assets:Broker", amount.Amount(val, "USD"), None, None, None, None),
                                data.Posting("Income:Dividends", amount.Amount(-val, "USD"), None, None, None, None),
                            ],
                        )
                    ]

            CONFIG = [LayoutPdfImporter(), PlumberPdfImporter()]
            """
        try Data(configPy.utf8).write(to: impDir.appendingPathComponent("import.py"))

        let document = try LedgerFiles.load(folder: folder)

        // 1. Test pdftotext -layout backed by PDFKit on a generated multi-column PDF
        let layoutPDF = folder.appendingPathComponent("broker.pdf")
        try generateTestPDF(
            at: layoutPDF,
            pages: [
                [
                    (x: 40, y: 740, text: "ACME BROKER STATEMENT"),
                    (x: 40, y: 700, text: "2026-04-12"),
                    (x: 130, y: 700, text: "Qualified Dividend"),
                    (x: 420, y: 700, text: "$42.18"),
                ]
            ]
        )
        let pendingLayout = try LedgerImportInbox.stageExternalFile(at: layoutPDF)
        defer { pendingLayout.cleanup() }
        let layoutResult = try LedgerImportEngine.extract(file: pendingLayout, folder: folder, document: document)
        try check(layoutResult.errorMessage == nil, "layout PDF extraction succeeded: \(layoutResult.errorMessage ?? "")")
        try check(layoutResult.selectedImporter?.hasSuffix("LayoutPdfImporter") == true, "identified LayoutPdfImporter")
        try check(layoutResult.items.count == 1, "extracted 1 dividend entry")
        try check(layoutResult.items[0].postings.count == 2 && layoutResult.items[0].postings[1].isAutoAmount, "preserved auto-balanced posting")
        try check(layoutResult.items[0].validationStatus(in: document, decimalSeparator: ".") == .autoBalanced, "auto-balanced posting validates")

        // 2. Test pdfplumber backed by PDFKit on a generated 2-page PDF
        let plumberPDF = folder.appendingPathComponent("rsu.pdf")
        try generateTestPDF(
            at: plumberPDF,
            pages: [
                [
                    (x: 40, y: 740, text: "RSU RELEASE NOTICE"),
                    (x: 40, y: 710, text: "Release Value: $125.00 USD"),
                ]
            ]
        )
        let pendingPlumber = try LedgerImportInbox.stageExternalFile(at: plumberPDF)
        defer { pendingPlumber.cleanup() }
        let plumberResult = try LedgerImportEngine.extract(file: pendingPlumber, folder: folder, document: document)
        try check(plumberResult.errorMessage == nil, "pdfplumber PDF extraction succeeded: \(plumberResult.errorMessage ?? "")")
        try check(plumberResult.selectedImporter?.hasSuffix("PlumberPdfImporter") == true, "identified PlumberPdfImporter")
        try check(plumberResult.items.count == 1 && plumberResult.items[0].narration == "RSU Vest", "extracted RSU Vest entry")
    }

    private static func inboxURLAndStaging() throws {
        let url = URL(string: "lupine-import://inbox/abc-123")!
        try check(LedgerImportInbox.inboxID(from: url) == "abc-123", "parsed custom inbox URL")
        let other = URL(string: "https://example.com/file.pdf")!
        try check(LedgerImportInbox.inboxID(from: other) == nil, "ignored unrelated URL scheme")

        let staged = try LedgerImportInbox.stageBytes(Data("a,b\n1,2\n".utf8), filename: "card export.csv")
        defer { staged.cleanup() }
        try check(staged.displayName == "card export.csv", "preserved staged filename")
        try check(FileManager.default.fileExists(atPath: staged.fileURL.path), "staged file written to temp")
    }

    private static func generateTestPDF(at url: URL, pages: [[(x: CGFloat, y: CGFloat, text: String)]]) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw LedgerFileError("Could not create CGContext PDF")
        }
        let font = CTFontCreateWithName("Courier" as CFString, 11, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]
        for page in pages {
            ctx.beginPDFPage(nil)
            for item in page {
                let attrStr = NSAttributedString(string: item.text, attributes: attrs)
                let line = CTLineCreateWithAttributedString(attrStr)
                ctx.textPosition = CGPoint(x: item.x, y: item.y)
                CTLineDraw(line, ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }
}
