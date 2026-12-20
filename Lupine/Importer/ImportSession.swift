import Foundation

struct ImportDraftPosting: Identifiable, Hashable, Sendable {
    let id: UUID
    var account: String
    var quantity: String
    var currency: String
    var negative: Bool
    var annotation: String
    var flag: String?
    var metaLines: [String]

    init(
        id: UUID = UUID(),
        account: String = "",
        quantity: String = "",
        currency: String = "CAD",
        negative: Bool = false,
        annotation: String = "",
        flag: String? = nil,
        metaLines: [String] = []
    ) {
        self.id = id
        self.account = account
        self.quantity = quantity
        self.currency = currency
        self.negative = negative
        self.annotation = annotation
        self.flag = flag
        self.metaLines = metaLines
    }

    var isAutoAmount: Bool {
        quantity.trimmingCharacters(in: .whitespaces).isEmpty && annotation.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func formattedLines(decimalSeparator: String) -> [String]? {
        let trimmedAccount = account.trimmingCharacters(in: .whitespaces)
        guard Beancount.validAccount(trimmedAccount) else { return nil }
        let flagPrefix = flag.map { $0.isEmpty ? "" : "\($0) " } ?? ""

        let trimmedQty = quantity.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: decimalSeparator, with: ".")
        let trimmedAnn = annotation.trimmingCharacters(in: .whitespaces)

        if trimmedQty.isEmpty {
            guard trimmedAnn.isEmpty else { return nil }
            return ["  \(flagPrefix)\(trimmedAccount)"] + metaLines
        }

        guard Beancount.validCurrency(currency),
              trimmedQty.range(of: #"^(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$"#, options: .regularExpression) != nil,
              Beancount.decimal(trimmedQty) != nil,
              !trimmedAnn.contains(where: \.isNewline),
              !trimmedAnn.contains("\0"),
              trimmedAnn.isEmpty || trimmedAnn.hasPrefix("{") || trimmedAnn.hasPrefix("@") else {
            return nil
        }
        let normalized = trimmedQty.hasPrefix(".") ? "0" + trimmedQty
            : trimmedQty.hasSuffix(".") ? String(trimmedQty.dropLast()) : trimmedQty
        let annSuffix = trimmedAnn.isEmpty ? "" : " " + trimmedAnn
        let mainLine = "  \(flagPrefix)\(trimmedAccount)  \(negative ? "-" : "")\(normalized) \(currency)\(annSuffix)"
        return [mainLine] + metaLines
    }
}

struct ImportDraftItem: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case transaction
        case directive(String)
    }

    enum ValidationStatus: Equatable, Sendable {
        case valid
        case autoBalanced
        case needsBooking
        case invalid(String)
        case unbalanced(LedgerTotals)

        var canImport: Bool {
            switch self {
            case .valid, .autoBalanced, .needsBooking: true
            case .invalid, .unbalanced: false
            }
        }
    }

    let id: UUID
    let original: LedgerImportedEntry
    var kind: Kind
    var date: Date
    var flag: String
    var payee: String
    var narration: String
    var tags: [String]
    var metaLines: [String]
    var metaDisplay: [LedgerImportMetaItem]
    var postings: [ImportDraftPosting]
    var rawDirective: String
    var isDuplicate: Bool
    var duplicateOf: LedgerImportDuplicateInfo?
    var isAccepted: Bool
    var isEdited: Bool
    var isImported: Bool
    var screenshot: ScreenshotSourceMeta?

    init(
        id: UUID = UUID(),
        original: LedgerImportedEntry,
        kind: Kind,
        date: Date,
        flag: String,
        payee: String,
        narration: String,
        tags: [String],
        metaLines: [String],
        metaDisplay: [LedgerImportMetaItem],
        postings: [ImportDraftPosting],
        rawDirective: String,
        isDuplicate: Bool,
        duplicateOf: LedgerImportDuplicateInfo?,
        isAccepted: Bool,
        isEdited: Bool,
        isImported: Bool,
        screenshot: ScreenshotSourceMeta? = nil
    ) {
        self.id = id
        self.original = original
        self.kind = kind
        self.date = date
        self.flag = flag
        self.payee = payee
        self.narration = narration
        self.tags = tags
        self.metaLines = metaLines
        self.metaDisplay = metaDisplay
        self.postings = postings
        self.rawDirective = rawDirective
        self.isDuplicate = isDuplicate
        self.duplicateOf = duplicateOf
        self.isAccepted = isAccepted
        self.isEdited = isEdited
        self.isImported = isImported
        self.screenshot = screenshot
    }

    init(
        id: UUID = UUID(),
        from entry: LedgerImportedEntry,
        defaultCurrency: String = "CAD",
        decimalSeparator: String = "."
    ) {
        self.id = id
        self.original = entry
        self.date = LedgerDates.parse(entry.date) ?? LedgerDates.calendar.startOfDay(for: .now)
        self.flag = (entry.flag?.isEmpty == false ? entry.flag! : "*")
        self.payee = entry.payee ?? ""
        self.narration = entry.narration ?? ""
        self.tags = entry.tags ?? []
        self.metaDisplay = entry.meta ?? []
        self.metaLines = (entry.meta ?? []).map(\.line)
        self.rawDirective = entry.formatted
        self.isDuplicate = entry.isDuplicate
        self.duplicateOf = entry.duplicateOf
        self.isAccepted = !entry.isDuplicate
        self.isEdited = false
        self.isImported = false
        self.screenshot = nil

        if entry.kind == "transaction" {
            self.kind = .transaction
            self.postings = (entry.postings ?? []).map { p in
                let rawNum = p.number?.trimmingCharacters(in: .whitespaces) ?? ""
                let negative = rawNum.hasPrefix("-")
                let absQty = negative ? String(rawNum.dropFirst()) : (rawNum.hasPrefix("+") ? String(rawNum.dropFirst()) : rawNum)
                let localizedQty = absQty.replacingOccurrences(of: ".", with: decimalSeparator)
                let cur = (p.currency?.isEmpty == false ? p.currency! : defaultCurrency)
                return ImportDraftPosting(
                    account: p.account,
                    quantity: localizedQty,
                    currency: cur,
                    negative: negative,
                    annotation: p.annotation,
                    flag: p.flag,
                    metaLines: p.meta.map { "  " + $0.line }
                )
            }
        } else {
            self.kind = .directive(entry.kind)
            self.postings = []
        }
    }

    var headline: String {
        switch kind {
        case .transaction:
            if !payee.isEmpty && !narration.isEmpty { return "\(payee) • \(narration)" }
            if !payee.isEmpty { return payee }
            if !narration.isEmpty { return narration }
            return "Transaction"
        case .directive(let label):
            if let acct = original.account, !acct.isEmpty {
                return "\(label.capitalized) · \(acct)"
            }
            return label.capitalized
        }
    }

    func needsAccountReview(in document: LedgerDocument) -> Bool {
        guard case .transaction = kind else { return false }
        return postings.contains { Self.postingNeedsReview($0.account, on: date, in: document) }
    }

    static func postingNeedsReview(_ account: String, on date: Date, in document: LedgerDocument) -> Bool {
        let trimmed = account.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || !Beancount.validAccount(trimmed) { return true }
        let upper = trimmed.uppercased()
        if upper.contains(":FIXME") || upper.contains(":TODO") || upper.contains(":UNKNOWN") {
            return true
        }
        return !isAccountOpenOrAutoOpened(trimmed, on: date, in: document)
    }

    static func isAccountOpenOrAutoOpened(_ account: String, on date: Date, in document: LedgerDocument) -> Bool {
        let day = LedgerDates.calendar.startOfDay(for: date)
        if let acct = document.accounts[account], acct.opened != nil {
            return acct.isOpen(on: day)
        }
        if document.booking.autoOpenParents.contains(where: { LedgerDocument.contains(account, in: $0) }) {
            return true
        }
        return false
    }

    func validationStatus(in document: LedgerDocument, decimalSeparator: String) -> ValidationStatus {
        switch kind {
        case .directive:
            let trimmed = rawDirective.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .invalid("Empty directive") }
            let parsed = Beancount.parse(Data(trimmed.utf8), path: document.root)
            if let issue = parsed.document.notices.first {
                return .invalid(issue.message)
            }
            return .valid

        case .transaction:
            guard postings.count >= 2 else { return .invalid("At least two postings are required.") }
            var blankCount = 0
            for posting in postings {
                guard let lines = posting.formattedLines(decimalSeparator: decimalSeparator), !lines.isEmpty else {
                    return .invalid("Invalid account or amount in posting.")
                }
                if posting.isAutoAmount { blankCount += 1 }
            }
            if blankCount > 1 {
                return .invalid("At most one posting can omit an amount.")
            }
            if blankCount == 1 {
                return .autoBalanced
            }

            // Convert into LedgerDraftPostings to reuse exact Beancount tolerance/booking check.
            let drafts = postings.map { p in
                LedgerDraftPosting(
                    account: p.account,
                    quantity: p.quantity,
                    currency: p.currency,
                    negative: p.negative,
                    annotation: p.annotation
                )
            }
            switch LedgerDraft.status(drafts, decimalSeparator: decimalSeparator, booking: document.booking) {
            case .balanced: return .valid
            case .autoBalanced: return .autoBalanced
            case .needsBooking: return .needsBooking
            case .unbalanced(let totals): return .unbalanced(totals)
            case .incomplete: return .invalid("Complete all postings.")
            case .invalid: return .invalid("Check posting amounts and annotations.")
            }
        }
    }

    func formattedBeancount(decimalSeparator: String) -> String? {
        switch kind {
        case .directive:
            let trimmed = rawDirective.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
            return trimmed.isEmpty ? nil : trimmed

        case .transaction:
            guard postings.count >= 2 else { return nil }
            var allPostingLines: [String] = []
            for posting in postings {
                guard let lines = posting.formattedLines(decimalSeparator: decimalSeparator) else { return nil }
                allPostingLines.append(contentsOf: lines)
            }
            let party = payee.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = narration.trimmingCharacters(in: .whitespacesAndNewlines)
            let heading = party.isEmpty ? Beancount.quote(notes) : "\(Beancount.quote(party)) \(Beancount.quote(notes))"
            var seenTags: Set<String> = []
            var normalizedTags: [String] = []
            for rawTag in tags {
                guard let normalized = LedgerDraft.normalizeTag(rawTag) else { return nil }
                if seenTags.insert(normalized).inserted { normalizedTags.append(normalized) }
            }
            let tagSuffix = normalizedTags.isEmpty ? "" : " " + normalizedTags.joined(separator: " ")
            let header = "\(LedgerDates.iso(date)) \(flag) \(heading)\(tagSuffix)"
            return ([header] + metaLines + allPostingLines).joined(separator: "\n")
        }
    }
}

struct LedgerImportExtractionResult: Sendable {
    var configPath: String
    var importers: [LedgerImporterInfo]
    var selectedImporter: String?
    var selectedAccount: String?
    var items: [ImportDraftItem]
    var errorMessage: String?
    var errorDetails: String?
    var stderr: String
    var screenshotImport: ScreenshotImportInfo? = nil
}

/// High-level import pipeline: stages iCloud scripts, invokes Python runtime, falls back to
/// on-device screenshot extraction for images when no script matches, and builds editable drafts.
enum LedgerImportEngine {
    static func resolveConfigPath(for document: LedgerDocument, in folder: URL) -> String {
        if let configured = document.importSettings.importConfig, !configured.isEmpty {
            return configured
        }
        // Sensible fallback matching Fava's common convention when no option is explicitly set.
        return "import/import.py"
    }

    static func hasImportConfig(for document: LedgerDocument, in folder: URL) -> Bool {
        if let configured = document.importSettings.importConfig, !configured.isEmpty {
            return true
        }
        let configPath = resolveConfigPath(for: document, in: folder)
        let base = folder.standardizedFileURL
        let rootDir = base.appendingPathComponent(document.root, isDirectory: false)
            .standardizedFileURL.deletingLastPathComponent()
        let primary = rootDir.appendingPathComponent(configPath, isDirectory: false).standardizedFileURL
        let fallback = base.appendingPathComponent(configPath, isDirectory: false).standardizedFileURL
        return FileManager.default.fileExists(atPath: primary.path)
            || FileManager.default.fileExists(atPath: fallback.path)
    }

    static func extractAsync(
        file: PendingImportFile,
        folder: URL,
        document: LedgerDocument,
        importerName: String? = nil,
        decimalSeparator: String = ".",
        runtimeOverrideURL: URL? = nil
    ) async throws -> LedgerImportExtractionResult {
        let isImage = ScreenshotImporter.isImageFile(file.fileURL)

        if importerName == ScreenshotImporter.importerID {
            var shot = try await Task.detached(priority: .userInitiated) {
                try await ScreenshotImporter.extract(
                    file: file,
                    document: document,
                    decimalSeparator: decimalSeparator
                )
            }.value
            // Keep any configured Python importers selectable in the menu too.
            if hasImportConfig(for: document, in: folder) {
                let pythonImporters = (try? await Task.detached(priority: .userInitiated) {
                    try LedgerImportEngine.identifyOnly(
                        file: file,
                        folder: folder,
                        document: document,
                        runtimeOverrideURL: runtimeOverrideURL
                    )
                }.value) ?? []
                shot.importers.append(contentsOf: pythonImporters.filter { $0.name != ScreenshotImporter.importerID })
            }
            return shot
        }

        if isImage && importerName == nil && !hasImportConfig(for: document, in: folder) {
            return try await Task.detached(priority: .userInitiated) {
                try await ScreenshotImporter.extract(
                    file: file,
                    document: document,
                    decimalSeparator: decimalSeparator
                )
            }.value
        }

        var result = try await Task.detached(priority: .userInitiated) {
            try extract(
                file: file,
                folder: folder,
                document: document,
                importerName: importerName,
                decimalSeparator: decimalSeparator,
                runtimeOverrideURL: runtimeOverrideURL
            )
        }.value

        if isImage {
            // If no Python script matched this image automatically, fall back to on-device screenshot AI.
            if importerName == nil && result.selectedImporter == nil && result.errorMessage == nil {
                var shot = try await Task.detached(priority: .userInitiated) {
                    try await ScreenshotImporter.extract(
                        file: file,
                        document: document,
                        decimalSeparator: decimalSeparator
                    )
                }.value
                let pythonImporters = result.importers.filter { $0.name != ScreenshotImporter.importerID }
                shot.importers.append(contentsOf: pythonImporters)
                return shot
            }
            if !result.importers.contains(where: { $0.name == ScreenshotImporter.importerID }) {
                result.importers.append(LedgerImporterInfo(
                    name: ScreenshotImporter.importerID,
                    shortName: ScreenshotImporter.importerShortName,
                    matched: false,
                    account: nil,
                    date: nil,
                    filename: nil,
                    error: nil
                ))
            }
        }
        return result
    }

    private static func identifyOnly(
        file: PendingImportFile,
        folder: URL,
        document: LedgerDocument,
        runtimeOverrideURL: URL?
    ) throws -> [LedgerImporterInfo] {
        let configPath = resolveConfigPath(for: document, in: folder)
        let workspace = try LedgerFiles.stageImportWorkspace(folder: folder, configRelativePath: configPath, rootPath: document.root)
        defer { workspace.cleanup() }
        let response = try LedgerPythonRuntime.run(
            action: "identify",
            configURL: workspace.configURL,
            ledgerRootURL: workspace.rootURL,
            fileURL: file.fileURL,
            importerName: nil,
            document: document,
            runtimeOverrideURL: runtimeOverrideURL
        )
        return response.importers ?? []
    }

    static func extract(
        file: PendingImportFile,
        folder: URL,
        document: LedgerDocument,
        importerName: String? = nil,
        decimalSeparator: String = ".",
        runtimeOverrideURL: URL? = nil
    ) throws -> LedgerImportExtractionResult {
        let configPath = resolveConfigPath(for: document, in: folder)
        let workspace = try LedgerFiles.stageImportWorkspace(folder: folder, configRelativePath: configPath, rootPath: document.root)
        defer { workspace.cleanup() }

        let response = try LedgerPythonRuntime.run(
            action: "identify_and_extract",
            configURL: workspace.configURL,
            ledgerRootURL: workspace.rootURL,
            fileURL: file.fileURL,
            importerName: importerName,
            document: document,
            runtimeOverrideURL: runtimeOverrideURL
        )

        let defaultCurrency = document.operatingCurrencies.first ?? "CAD"
        if !response.ok {
            // If extraction failed (e.g. BettermentImporter refusing single-PDF extract), also run identify
            // so the user can see which importer matched and potentially pick another.
            var importers = response.importers ?? []
            var matchedName = importerName ?? response.selectedImporter
            if importers.isEmpty {
                if let idResp = try? LedgerPythonRuntime.run(
                    action: "identify",
                    configURL: workspace.configURL,
                    ledgerRootURL: workspace.rootURL,
                    fileURL: file.fileURL,
                    importerName: nil,
                    document: document,
                    runtimeOverrideURL: runtimeOverrideURL
                ), idResp.ok {
                    importers = idResp.importers ?? []
                    if matchedName == nil {
                        matchedName = idResp.selectedImporter
                    }
                }
            }
            return LedgerImportExtractionResult(
                configPath: configPath,
                importers: importers,
                selectedImporter: matchedName,
                selectedAccount: response.selectedAccount,
                items: [],
                errorMessage: response.error ?? "Import script failed.",
                errorDetails: response.traceback,
                stderr: response.stderr ?? ""
            )
        }

        let items = (response.entries ?? []).map { entry in
            ImportDraftItem(from: entry, defaultCurrency: defaultCurrency, decimalSeparator: decimalSeparator)
        }
        return LedgerImportExtractionResult(
            configPath: configPath,
            importers: response.importers ?? [],
            selectedImporter: response.selectedImporter,
            selectedAccount: response.selectedAccount,
            items: items,
            errorMessage: nil,
            errorDetails: nil,
            stderr: response.stderr ?? ""
        )
    }
}
