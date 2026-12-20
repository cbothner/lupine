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
        try screenshotParsingAndNormalization()
        try screenshotCommonLegSignFlipAndDuplicates()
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

    private static func screenshotParsingAndNormalization() throws {
        let ref = LedgerDates.parse("2026-12-20")!
        try check(ScreenshotImporter.isImageFile(URL(fileURLWithPath: "/tmp/shot.png")), "png recognized as image")
        try check(ScreenshotImporter.isImageFile(URL(fileURLWithPath: "/tmp/shot.HEIC")), "heic recognized as image")
        try check(!ScreenshotImporter.isImageFile(URL(fileURLWithPath: "/tmp/stmt.pdf")), "pdf not image")
        try check(!ScreenshotImporter.isImageFile(URL(fileURLWithPath: "/tmp/stmt.csv")), "csv not image")

        let fileRef = ScreenshotImporter.referenceDate(for: URL(fileURLWithPath: "/tmp/Screenshot 2026-12-20 at 12.26.37.png"))
        try check(LedgerDates.iso(fileRef) == "2026-12-20", "extracted reference date from screenshot filename")

        try check(ScreenshotImporter.parseDateText("DECEMBER 15, 2026", referenceDate: ref).map(LedgerDates.iso) == "2026-12-15", "full uppercase month date")
        try check(ScreenshotImporter.parseDateText("20 DEC", referenceDate: ref).map(LedgerDates.iso) == "2026-12-20", "yearless day-month date")
        try check(ScreenshotImporter.parseDateText("15 déc. 2026", referenceDate: ref).map(LedgerDates.iso) == "2026-12-15", "French abbreviated month date")
        let janRef = LedgerDates.parse("2027-01-03")!
        try check(ScreenshotImporter.parseDateText("29 DEC", referenceDate: janRef).map(LedgerDates.iso) == "2026-12-29", "yearless December date rolls back in early January")
        try check(ScreenshotImporter.parseDateText("Yesterday", referenceDate: ref).map(LedgerDates.iso) == "2026-12-19", "relative yesterday")

        let minusAmt = ScreenshotImporter.parseAmountText("\u{2212} $97.76 CAD", defaultCurrency: "CAD")
        try check(minusAmt?.isNegative == true && minusAmt?.unsignedText == "97.76" && minusAmt?.currency == "CAD" && minusAmt?.currencyExplicit == true, "unicode minus with explicit CAD")
        let unsignedAmt = ScreenshotImporter.parseAmountText("$49.44", defaultCurrency: "CAD")
        try check(unsignedAmt?.isNegative == false && unsignedAmt?.unsignedText == "49.44" && unsignedAmt?.currencyExplicit == false, "unsigned dollar amount marks currency implicit")
        let parenAmt = ScreenshotImporter.parseAmountText("(1,234.56) USD", defaultCurrency: "CAD")
        try check(parenAmt?.isNegative == true && parenAmt?.unsignedText == "1234.56" && parenAmt?.currency == "USD", "parenthesized negative grouped amount")
        let eurCommaAmt = ScreenshotImporter.parseAmountText("12,34 EUR", defaultCurrency: "CAD")
        try check(eurCommaAmt?.isNegative == false && eurCommaAmt?.unsignedText == "12.34" && eurCommaAmt?.currency == "EUR", "comma decimal EUR amount")
    }

    private static func screenshotCommonLegSignFlipAndDuplicates() throws {
        let folder = try makeTempDir("screenshot")
        defer { try? FileManager.default.removeItem(at: folder) }

        let ledgerText = """
            option "operating_currency" "CAD"
            2020-01-01 open Assets:Wealthsimple:Chequing CAD
            2020-01-01 open Liabilities:Wealthsimple:CreditCard CAD
            2020-01-01 open Liabilities:RBC:Visa CAD
            2020-01-01 open Expenses:Groceries CAD
            2020-01-01 open Expenses:FIXME CAD

            2026-12-15 * "Rch Kiwico" "Purchase"
              Liabilities:Wealthsimple:CreditCard  -97.76 CAD
              Expenses:FIXME  97.76 CAD

            2026-12-19 * "Rb - Epicerie 8628 Montre"
              Liabilities:RBC:Visa  -17.99 CAD
              Expenses:Groceries  17.99 CAD
            """
        try Data(ledgerText.utf8).write(to: folder.appendingPathComponent("ledger.beancount"))
        let document = try LedgerFiles.load(folder: folder)
        let ref = LedgerDates.parse("2026-12-20")!

        // Pattern A: Wealthsimple activity list (explicit minus signs + account hint + explicit CAD).
        let activityRows: [ScreenshotOCRRow] = [
            .init(text: "12:28 :", tokens: ["12:28 :"], minY: 0.95, maxY: 0.97, midY: 0.96),
            .init(text: "Activity", tokens: ["Activity"], minY: 0.89, maxY: 0.91, midY: 0.90),
            .init(text: "Quick filters v  |  Wealthsimple credit card v", tokens: ["Quick filters v", "Wealthsimple credit card v"], minY: 0.84, maxY: 0.86, midY: 0.85),
            .init(text: "DECEMBER 15, 2026", tokens: ["DECEMBER 15, 2026"], minY: 0.77, maxY: 0.79, midY: 0.78),
            .init(text: "Rch Kiwico  |  - $97.76 CAD", tokens: ["Rch Kiwico", "- $97.76 CAD"], minY: 0.74, maxY: 0.76, midY: 0.75),
            .init(text: "Purchase", tokens: ["Purchase"], minY: 0.72, maxY: 0.73, midY: 0.725),
            .init(text: "Wealthsimple credit card", tokens: ["Wealthsimple credit card"], minY: 0.70, maxY: 0.71, midY: 0.705),
            .init(text: "DECEMBER 12, 2026", tokens: ["DECEMBER 12, 2026"], minY: 0.63, maxY: 0.65, midY: 0.64),
            .init(text: "Calvinklein-Esw-Ca  |  $21.00 CAD", tokens: ["Calvinklein-Esw-Ca", "$21.00 CAD"], minY: 0.60, maxY: 0.62, midY: 0.61),
            .init(text: "Refund", tokens: ["Refund"], minY: 0.58, maxY: 0.59, midY: 0.585),
            .init(text: "Wealthsimple credit card", tokens: ["Wealthsimple credit card"], minY: 0.56, maxY: 0.57, midY: 0.565),
            .init(text: "DECEMBER 9, 2026", tokens: ["DECEMBER 9, 2026"], minY: 0.49, maxY: 0.51, midY: 0.50),
            .init(text: "Credit card payment  |  $939.19 CAD", tokens: ["Credit card payment", "$939.19 CAD"], minY: 0.46, maxY: 0.48, midY: 0.47),
            .init(text: "From: Chequing", tokens: ["From: Chequing"], minY: 0.44, maxY: 0.45, midY: 0.445),
            .init(text: "Wealthsimple credit card", tokens: ["Wealthsimple credit card"], minY: 0.42, maxY: 0.43, midY: 0.425),
        ]
        let activityOCR = ScreenshotOCRDocument(rows: activityRows, groupedText: activityRows.map(\.text).joined(separator: "\n"), recognitionMode: "accurate")
        let activityHeuristic = ScreenshotImporter.parseTransactionsHeuristically(rows: activityRows)
        let activityResult = ScreenshotImporter.buildResult(from: activityHeuristic, ocr: activityOCR, document: document, referenceDate: ref)
        try check(activityResult.screenshotImport?.suggestedAccount == "Liabilities:Wealthsimple:CreditCard", "matched Wealthsimple credit card over Chequing")
        try check(activityResult.items.count == 3, "parsed all 3 Activity rows including payment")
        try check(activityResult.items[0].isDuplicate && !activityResult.items[0].isAccepted, "flagged existing Rch Kiwico duplicate")
        try check(activityResult.items[0].postings[0].negative && !activityResult.items[1].postings[0].negative, "preserved purchase negative and refund positive")
        try check(activityResult.items[2].narration == "From: Chequing", "kept payment subtitle")
        try check(activityResult.items[1].postings[1].account == "Expenses:FIXME", "defaulted counterpart leg to Expenses:FIXME")

        // Verify sign reconciliation overrides hallucinated minus sign on unsigned OCR row.
        let cardRows: [ScreenshotOCRRow] = [
            .init(text: "Transactions", tokens: ["Transactions"], minY: 0.90, maxY: 0.92, midY: 0.91),
            .init(text: "Fizz  |  $49.44 >", tokens: ["Fizz", "$49.44 >"], minY: 0.85, maxY: 0.87, midY: 0.86),
            .init(text: "20 DEC", tokens: ["20 DEC"], minY: 0.83, maxY: 0.84, midY: 0.835),
            .init(text: "Rb - Epicerie 8628 Montre  |  $17.99", tokens: ["Rb - Epicerie 8628 Montre", "$17.99"], minY: 0.70, maxY: 0.72, midY: 0.71),
            .init(text: "19 DEC", tokens: ["19 DEC"], minY: 0.68, maxY: 0.69, midY: 0.685),
        ]
        let cardOCR = ScreenshotOCRDocument(rows: cardRows, groupedText: cardRows.map(\.text).joined(separator: "\n"), recognitionMode: "accurate")
        let cardRawWithHallucinatedMinus = ScreenshotRawExtraction(
            accountHint: "",
            transactions: [
                .init(dateText: "20 DEC", payee: "Fizz", note: "", amountText: "- $49.44"),
                .init(dateText: "19 DEC", payee: "Rb - Epicerie 8628 Montre", note: "", amountText: "- $17.99"),
            ],
            engineLabel: "Apple Intelligence (Vision + OCR)",
            usedAI: true,
            statusNote: nil
        )
        var cardResult = ScreenshotImporter.buildResult(from: cardRawWithHallucinatedMinus, ocr: cardOCR, document: document, referenceDate: ref)
        try check(cardResult.screenshotImport?.allAmountsUnsigned == true, "reconciled hallucinated minus signs back to OCR unsigned state")
        try check(cardResult.screenshotImport?.hasImplicitCurrency == true, "flagged implicit currency")
        try check(cardResult.screenshotImport?.suggestedAccount == nil, "no account hint yields nil suggested account")
        try check(cardResult.items.allSatisfy { !$0.postings[0].negative }, "as-shown amounts are positive before flipping")

        // Select RBC Visa and flip signs: duplicate on 2026-12-19 (-17.99 CAD) should light up.
        ScreenshotImporter.applyCommonAccount("Liabilities:RBC:Visa", to: &cardResult.items)
        for i in cardResult.items.indices {
            ScreenshotImporter.applySignFlip(true, to: &cardResult.items[i])
        }
        ScreenshotImporter.markDuplicates(in: &cardResult.items, commonAccount: "Liabilities:RBC:Visa", document: document, respectedManualIDs: [])
        try check(!cardResult.items[0].isDuplicate && cardResult.items[0].isAccepted, "new Fizz entry accepted")
        try check(cardResult.items[1].isDuplicate && !cardResult.items[1].isAccepted, "RBC duplicate detected after selecting account and flipping signs")

        // Switch implicit currency to USD and verify both legs update cleanly + save to disk.
        ScreenshotImporter.applyImplicitCurrency("USD", to: &cardResult.items)
        try check(cardResult.items[0].postings.allSatisfy { $0.currency == "USD" }, "updated implicit currency across both legs")
        cardResult.items[0].postings[1].account = "Expenses:Groceries"
        guard let formatted = cardResult.items[0].formattedBeancount(decimalSeparator: ".") else {
            throw LedgerFileError("Failed to format screenshot entry")
        }
        let saved = try LedgerFiles.save(.appendEntries(path: "ledger.beancount", entries: [formatted]), in: folder, document: document)
        try check(saved.notices.isEmpty && saved.transactions.count == 3, "saved screenshot transaction cleanly with zero notices")
        try check(saved.transactions.last?.postings.first?.units == LedgerAmount(number: Decimal(string: "-49.44")!, currency: "USD"), "persisted flipped USD amount")

        // Verify fast-OCR fallback does not erase a minus sign detected by the AI model.
        let fastRows: [ScreenshotOCRRow] = [
            .init(text: "Rch Kiwico  |  $97.76 CAD", tokens: ["Rch Kiwico", "$97.76 CAD"], minY: 0.74, maxY: 0.76, midY: 0.75),
        ]
        let fastOCR = ScreenshotOCRDocument(rows: fastRows, groupedText: fastRows[0].text, recognitionMode: "fast")
        let fastRaw = ScreenshotRawExtraction(
            accountHint: "Wealthsimple credit card",
            transactions: [.init(dateText: "DECEMBER 15, 2026", payee: "Rch Kiwico", note: "Purchase", amountText: "- $97.76 CAD")],
            engineLabel: "Apple Intelligence (Vision + OCR)",
            usedAI: true,
            statusNote: nil
        )
        let fastResult = ScreenshotImporter.buildResult(from: fastRaw, ocr: fastOCR, document: document, referenceDate: ref)
        try check(fastResult.items.count == 1 && fastResult.items[0].postings[0].negative, "fast OCR absence of minus does not erase AI-detected minus sign")
        try check(fastResult.items[0].isDuplicate && !fastResult.items[0].isAccepted, "fast OCR reconciled item still detects duplicate")

        // Verify multimodal double-emission on a single cropped row collapses to 1 entry.
        let cropRows: [ScreenshotOCRRow] = [
            .init(text: "Pitou Minou & Compagnons  |  $35.42  |  >", tokens: ["Pitou Minou & Compagnons", "$35.42", ">"], minY: 0.53, maxY: 0.78, midY: 0.65),
            .init(text: "20 DEC", tokens: ["20 DEC"], minY: 0.35, maxY: 0.48, midY: 0.41),
        ]
        let cropOCR = ScreenshotOCRDocument(rows: cropRows, groupedText: cropRows.map(\.text).joined(separator: "\n"), recognitionMode: "accurate")
        let cropRawDup = ScreenshotRawExtraction(
            accountHint: "",
            transactions: [
                .init(dateText: "20 DEC", payee: "Pitou Minou & Compagnons", note: "", amountText: "$35.42"),
                .init(dateText: "20 DEC", payee: "Pitou Minou & Compagnons", note: "", amountText: "$35.42"),
            ],
            engineLabel: "Apple Intelligence (Vision + OCR)",
            usedAI: true,
            statusNote: nil
        )
        let cropResult = ScreenshotImporter.buildResult(from: cropRawDup, ocr: cropOCR, document: document, referenceDate: ref)
        try check(cropResult.items.count == 1, "collapsed duplicated AI emission of a single OCR transaction")

        // Verify two genuine identical charges in OCR are both preserved.
        let twoCoffeesRows: [ScreenshotOCRRow] = [
            .init(text: "Cafe Local  |  $5.00", tokens: ["Cafe Local", "$5.00"], minY: 0.70, maxY: 0.75, midY: 0.725),
            .init(text: "20 DEC", tokens: ["20 DEC"], minY: 0.65, maxY: 0.69, midY: 0.67),
            .init(text: "Cafe Local  |  $5.00", tokens: ["Cafe Local", "$5.00"], minY: 0.50, maxY: 0.55, midY: 0.525),
            .init(text: "20 DEC", tokens: ["20 DEC"], minY: 0.45, maxY: 0.49, midY: 0.47),
        ]
        let twoCoffeesOCR = ScreenshotOCRDocument(rows: twoCoffeesRows, groupedText: twoCoffeesRows.map(\.text).joined(separator: "\n"), recognitionMode: "accurate")
        let twoCoffeesRaw = ScreenshotRawExtraction(
            accountHint: "",
            transactions: [
                .init(dateText: "20 DEC", payee: "Cafe Local", note: "", amountText: "$5.00"),
                .init(dateText: "20 DEC", payee: "Cafe Local", note: "", amountText: "$5.00"),
            ],
            engineLabel: "Apple Intelligence (Vision + OCR)",
            usedAI: true,
            statusNote: nil
        )
        let twoCoffeesResult = ScreenshotImporter.buildResult(from: twoCoffeesRaw, ocr: twoCoffeesOCR, document: document, referenceDate: ref)
        try check(twoCoffeesResult.items.count == 2, "preserved two genuine identical transactions seen twice in OCR")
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
