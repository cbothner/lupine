import Foundation
import Darwin

/// Strongly typed request/response structures exchanged with `lupine_import_runner.py`.
struct LedgerImporterInfo: Identifiable, Hashable, Codable, Sendable {
    var name: String
    var shortName: String
    var matched: Bool
    var account: String?
    var date: String?
    var filename: String?
    var error: String?

    var id: String { name }
}

struct LedgerImportMetaItem: Hashable, Codable, Sendable {
    var key: String
    var value: String
    var line: String
}

struct LedgerImportDuplicateInfo: Hashable, Codable, Sendable {
    var date: String
    var payee: String
    var narration: String
    var title: String
    var summary: String
    var path: String
    var line: Int
}

struct LedgerImportedPosting: Hashable, Codable, Sendable {
    var account: String
    var number: String?
    var currency: String?
    var annotation: String
    var flag: String?
    var meta: [LedgerImportMetaItem]
}

struct LedgerImportedEntry: Hashable, Codable, Sendable {
    var kind: String
    var date: String
    var flag: String?
    var payee: String?
    var narration: String?
    var tags: [String]?
    var meta: [LedgerImportMetaItem]?
    var postings: [LedgerImportedPosting]?
    var account: String?
    var number: String?
    var currency: String?
    var comment: String?
    var isDuplicate: Bool
    var duplicateOf: LedgerImportDuplicateInfo?
    var formatted: String
}

struct LedgerImportRunnerResponse: Codable, Sendable {
    var ok: Bool
    var importers: [LedgerImporterInfo]?
    var selectedImporter: String?
    var selectedAccount: String?
    var entries: [LedgerImportedEntry]?
    var error: String?
    var errorType: String?
    var traceback: String?
    var stdout: String?
    var stderr: String?
}

struct LedgerPythonImportError: LocalizedError, Sendable {
    let message: String
    let details: String?
    var errorDescription: String? { message }

    init(_ message: String, details: String? = nil) {
        self.message = message
        self.details = details
    }
}

#if os(iOS)
private typealias LedgerPDFExtractCFunction = @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("LupinePythonRunJSON")
private func LupinePythonRunJSON(_ requestJSON: UnsafePointer<CChar>, _ callback: LedgerPDFExtractCFunction?) -> UnsafeMutablePointer<CChar>?

private func ledgerPDFBridgeCallback(_ rawJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    let json = rawJSON.map { String(cString: $0) } ?? "{}"
    let response = LedgerPDFExtractor.handleJSONRequest(json)
    return strdup(response)
}
#endif

/// Runs the user's Python Fava/beangulp import config against an incoming statement file.
enum LedgerPythonRuntime {
    private struct RequestPayload: Encodable {
        var action: String
        var configPath: String
        var ledgerRoot: String?
        var filePath: String
        var importerName: String?
        var existing: [ExistingPayload]
    }

    private struct ExistingCostPayload: Encodable {
        var number: String?
        var per: String?
        var total: String?
        var currency: String?
        var date: String?
        var label: String?
        var merge: Bool?
    }

    private struct ExistingPricePayload: Encodable {
        var number: String
        var currency: String
    }

    private struct ExistingPostingPayload: Encodable {
        var account: String
        var number: String?
        var currency: String?
        var cost: ExistingCostPayload?
        var price: ExistingPricePayload?
        var meta: [String: String]?
    }

    private struct ExistingPayload: Encodable {
        var kind: String
        var date: String
        var path: String
        var line: Int
        var flag: String?
        var payee: String?
        var narration: String?
        var tags: [String]?
        var meta: [String: String]?
        var postings: [ExistingPostingPayload]?
        var account: String?
        var number: String?
        var currency: String?
        var tolerance: String?
        var comment: String?
    }

    static func run(
        action: String = "identify_and_extract",
        configURL: URL,
        ledgerRootURL: URL?,
        fileURL: URL,
        importerName: String? = nil,
        document: LedgerDocument,
        runtimeOverrideURL: URL? = nil
    ) throws -> LedgerImportRunnerResponse {
        let existing = serializeExisting(from: document)
        let payload = RequestPayload(
            action: action,
            configPath: configURL.path,
            ledgerRoot: ledgerRootURL?.path,
            filePath: fileURL.path,
            importerName: importerName,
            existing: existing
        )
        let requestData = try JSONEncoder().encode(payload)
        guard let requestString = String(data: requestData, encoding: .utf8) else {
            throw LedgerPythonImportError("Could not encode import request.")
        }

        let responseJSON = try executeJSON(
            requestString,
            inputFileURL: fileURL,
            runtimeOverrideURL: runtimeOverrideURL
        )

        guard let responseData = responseJSON.data(using: .utf8) else {
            throw LedgerPythonImportError("Invalid UTF-8 response from Python runtime.")
        }
        let decoded: LedgerImportRunnerResponse
        do {
            decoded = try JSONDecoder().decode(LedgerImportRunnerResponse.self, from: responseData)
        } catch {
            throw LedgerPythonImportError("Could not decode Python importer response.", details: responseJSON)
        }
        return decoded
    }

    private static func executeJSON(
        _ requestJSON: String,
        inputFileURL: URL,
        runtimeOverrideURL: URL?
    ) throws -> String {
        #if os(iOS)
        _ = inputFileURL
        _ = runtimeOverrideURL
        let rawResult: UnsafeMutablePointer<CChar>? = requestJSON.withCString { cStr in
            LupinePythonRunJSON(cStr, ledgerPDFBridgeCallback)
        }
        guard let rawResult else {
            throw LedgerPythonImportError("Embedded Python runtime returned no response.")
        }
        defer { free(rawResult) }
        return String(cString: rawResult)
        #elseif os(macOS)
        let runtimeDir = try resolveMacRuntimeDirectory(override: runtimeOverrideURL)
        var pdfCacheFile: URL?
        if inputFileURL.pathExtension.lowercased() == "pdf",
           let cached = LedgerPDFExtractor.preextractCache(for: inputFileURL) {
            let cacheURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("lupine-pdf-cache-\(UUID().uuidString).json")
            let map = [inputFileURL.standardizedFileURL.resolvingSymlinksInPath().path: cached]
            let data = try JSONEncoder().encode(map)
            try data.write(to: cacheURL, options: .atomic)
            pdfCacheFile = cacheURL
        }
        defer {
            if let pdfCacheFile {
                try? FileManager.default.removeItem(at: pdfCacheFile)
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-B", "-m", "lupine_import_runner"]

        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = runtimeDir.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONUTF8"] = "1"
        if let pdfCacheFile {
            env["LUPINE_PDF_CACHE"] = pdfCacheFile.path
        }
        process.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        if let data = requestJSON.data(using: .utf8) {
            try stdinPipe.fileHandleForWriting.write(contentsOf: data)
        }
        try stdinPipe.fileHandleForWriting.close()

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let outString = String(data: outData, encoding: .utf8), !outString.isEmpty else {
            let errString = String(data: errData, encoding: .utf8) ?? "python3 exited with code \(process.terminationStatus)"
            throw LedgerPythonImportError("Python import runner failed: \(errString)")
        }
        return outString
        #else
        _ = requestJSON
        _ = inputFileURL
        _ = runtimeOverrideURL
        throw LedgerPythonImportError("Python import scripts are not supported on this platform.")
        #endif
    }

    #if os(macOS)
    private static func resolveMacRuntimeDirectory(override: URL?) throws -> URL {
        let fm = FileManager.default
        if let override, fm.fileExists(atPath: override.appendingPathComponent("lupine_import_runner.py").path) {
            return override
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("PythonRuntime", isDirectory: true),
           fm.fileExists(atPath: bundled.appendingPathComponent("lupine_import_runner.py").path) {
            return bundled
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("PythonRuntime", isDirectory: true)
        if fm.fileExists(atPath: cwd.appendingPathComponent("lupine_import_runner.py").path) {
            return cwd
        }
        var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<5 {
            let candidate = cursor.appendingPathComponent("PythonRuntime", isDirectory: true)
            if fm.fileExists(atPath: candidate.appendingPathComponent("lupine_import_runner.py").path) {
                return candidate
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        throw LedgerPythonImportError("Could not locate PythonRuntime directory.")
    }
    #endif

    private static func serializeExisting(from document: LedgerDocument) -> [ExistingPayload] {
        var items: [ExistingPayload] = []
        items.reserveCapacity(document.transactions.count + document.balanceAssertions.count + document.notes.count)

        for tx in document.transactions {
            let postings: [ExistingPostingPayload] = tx.postings.map { posting in
                let costPayload: ExistingCostPayload?
                if let lotCost = posting.positions.first?.cost, posting.positions.count == 1 {
                    costPayload = ExistingCostPayload(
                        number: decimalString(lotCost.rate.number),
                        per: nil,
                        total: nil,
                        currency: lotCost.rate.currency,
                        date: LedgerDates.iso(lotCost.date),
                        label: lotCost.label,
                        merge: nil
                    )
                } else if let spec = posting.cost {
                    costPayload = ExistingCostPayload(
                        number: nil,
                        per: spec.per.map(decimalString),
                        total: spec.total.map(decimalString),
                        currency: spec.currency,
                        date: spec.date.map(LedgerDates.iso),
                        label: spec.label,
                        merge: spec.merge
                    )
                } else {
                    costPayload = nil
                }

                let pricePayload: ExistingPricePayload? = posting.unitPrice.map {
                    ExistingPricePayload(number: decimalString($0.number), currency: $0.currency)
                }

                return ExistingPostingPayload(
                    account: posting.account,
                    number: posting.units.map { decimalString($0.number) },
                    currency: posting.units?.currency,
                    cost: costPayload,
                    price: pricePayload,
                    meta: posting.meta.isEmpty ? nil : posting.meta
                )
            }

            items.append(ExistingPayload(
                kind: "transaction",
                date: LedgerDates.iso(tx.date),
                path: tx.source?.path ?? "",
                line: tx.source?.line ?? 0,
                flag: tx.flag,
                payee: tx.payee,
                narration: tx.narration,
                tags: tx.tags,
                meta: tx.meta.isEmpty ? nil : tx.meta,
                postings: postings,
                account: nil,
                number: nil,
                currency: nil,
                tolerance: nil,
                comment: nil
            ))
        }

        for assertion in document.balanceAssertions {
            items.append(ExistingPayload(
                kind: "balance",
                date: LedgerDates.iso(assertion.date),
                path: assertion.path,
                line: assertion.line,
                flag: nil,
                payee: nil,
                narration: nil,
                tags: nil,
                meta: nil,
                postings: nil,
                account: assertion.account,
                number: decimalString(assertion.amount.number),
                currency: assertion.amount.currency,
                tolerance: assertion.tolerance.map(decimalString),
                comment: nil
            ))
        }

        for note in document.notes {
            items.append(ExistingPayload(
                kind: "note",
                date: LedgerDates.iso(note.date),
                path: note.path,
                line: note.line,
                flag: nil,
                payee: nil,
                narration: nil,
                tags: nil,
                meta: nil,
                postings: nil,
                account: note.account,
                number: nil,
                currency: nil,
                tolerance: nil,
                comment: note.comment
            ))
        }

        return items
    }

    private static func decimalString(_ value: Decimal) -> String {
        NSDecimalNumber(decimal: value).stringValue
    }
}
