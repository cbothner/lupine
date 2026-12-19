import Foundation
import Darwin
import CryptoKit

struct LedgerFileError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

/// File access failures are distinct from invalid drafts and optimistic-write conflicts.
struct LedgerAccessError: LocalizedError, Sendable {
    let message: String
    let isPermissionDenied: Bool
    let isOutsideFolder: Bool
    let outsidePattern: String?
    let outsideBaseDirectory: URL?
    var errorDescription: String? { message }

    init(_ error: Error) {
        message = error.localizedDescription
        if let access = error as? LedgerAccessError {
            isPermissionDenied = access.isPermissionDenied
            isOutsideFolder = access.isOutsideFolder
            outsidePattern = access.outsidePattern
            outsideBaseDirectory = access.outsideBaseDirectory
        } else if let outside = error as? LedgerOutsideFolderError {
            isPermissionDenied = false
            isOutsideFolder = true
            outsidePattern = outside.pattern
            outsideBaseDirectory = outside.baseDirectory
        } else {
            isPermissionDenied = LedgerFiles.isPermissionError(error)
            isOutsideFolder = false
            outsidePattern = nil
            outsideBaseDirectory = nil
        }
    }
}

struct LedgerOutsideFolderError: LocalizedError, Sendable {
    let message: String
    let pattern: String?
    let baseDirectory: URL?
    var errorDescription: String? { message }

    init(_ message: String, pattern: String? = nil, baseDirectory: URL? = nil) {
        self.message = message
        self.pattern = pattern
        self.baseDirectory = baseDirectory
    }
}

struct LedgerFolderRequest: Equatable, Sendable {
    let file: URL
    let folder: URL
    let includes: [String]
    let includeCount: Int
    let issue: String?
    let fileName: String
    let folderName: String
    let primaryRelativePath: String
    let locationTrail: String

    init(file: URL, folder: URL, includes: [String] = [], includeCount: Int? = nil, issue: String? = nil) {
        self.file = file
        self.folder = folder
        self.includes = Array(includes.prefix(3))
        self.includeCount = includeCount ?? includes.count
        self.issue = issue
        let fName = file.lastPathComponent
        let dName = folder.lastPathComponent
        self.fileName = fName
        self.folderName = dName.isEmpty ? folder.path : dName
        self.primaryRelativePath = LedgerFiles.relativePath(of: file, inside: folder) ?? fName
        self.locationTrail = LedgerFiles.displayTrail(for: folder)
    }
}

struct LedgerNeedsFolderAccessError: LocalizedError, Sendable {
    let request: LedgerFolderRequest
    var file: URL { request.file }
    let message: String
    var errorDescription: String? { message }

    init(file: URL, folder: URL? = nil, includes: [String] = [], includeCount: Int? = nil, issue: String? = nil, message: String? = nil) {
        let targetFolder = folder ?? LedgerFiles.requiredFolder(for: file, includePatterns: includes)
        let req = LedgerFolderRequest(file: file, folder: targetFolder, includes: includes, includeCount: includeCount, issue: issue)
        self.request = req
        self.message = message ?? "Select the “\(req.folderName)” folder so Lupine can read “\(req.fileName)” and its included files."
    }

    init(request: LedgerFolderRequest, message: String? = nil) {
        self.request = request
        self.message = message ?? "Select the “\(request.folderName)” folder so Lupine can read “\(request.fileName)” and its included files."
    }
}

enum LedgerFiles {
    static let defaultRootName = "ledger.beancount"

    /// Identifies either a bookmarked folder + relative root path, or a single bookmarked file.
    enum Location: Equatable, Sendable {
        case folder(URL, rootPath: String)
        case file(URL)

        var folder: URL? {
            if case .folder(let url, _) = self { return url }
            return nil
        }

        var file: URL? {
            if case .file(let url) = self { return url }
            return nil
        }

        var hasFolderAccess: Bool {
            if case .folder = self { return true }
            return false
        }

        var accessURL: URL {
            switch self {
            case .folder(let url, _): url
            case .file(let url): url
            }
        }

        var baseURL: URL {
            switch self {
            case .folder(let url, _): url
            case .file(let url): url.deletingLastPathComponent()
            }
        }

        var rootPath: String {
            switch self {
            case .folder(_, let path):
                let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? LedgerFiles.defaultRootName : trimmed
            case .file(let url):
                return url.lastPathComponent
            }
        }

        var rootFileURL: URL {
            switch self {
            case .folder(let url, let path):
                url.appendingPathComponent(path, isDirectory: false)
            case .file(let url):
                url
            }
        }

        /// Stable identity for per-ledger preferences and switching detection.
        var storageKey: String {
            rootFileURL.standardizedFileURL.resolvingSymlinksInPath().path
        }
    }

    static func relativePath(of file: URL, inside folder: URL) -> String? {
        withAccess(to: folder) {
            withAccess(to: file) {
                let root = folder.standardizedFileURL.resolvingSymlinksInPath().path
                let path = file.standardizedFileURL.resolvingSymlinksInPath().path
                let prefix = root.hasSuffix("/") ? root : root + "/"
                guard path.hasPrefix(prefix) else { return nil }
                let rel = String(path.dropFirst(prefix.count))
                return rel.isEmpty ? nil : rel
            }
        }
    }

    /// Computes the lowest common folder covering `file` and every `include` pattern inside it.
    static func requiredFolder(for file: URL, includePatterns: [String]) -> URL {
        let fileDir = file.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        var ancestor = fileDir
        for rawPattern in includePatterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }
            guard let targetDir = includeBaseDirectory(for: pattern, relativeTo: fileDir) else { continue }
            ancestor = commonAncestor(of: ancestor, and: targetDir, fallback: fileDir)
        }
        return ancestor
    }

    /// Expands `currentFolder` upward to also cover an escaping include pattern.
    static func requiredFolder(covering currentFolder: URL, file: URL, pattern: String, baseDirectory: URL) -> URL {
        let fileDir = file.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        var ancestor = commonAncestor(
            of: currentFolder.standardizedFileURL.resolvingSymlinksInPath(),
            and: fileDir,
            fallback: fileDir
        )
        if let targetDir = includeBaseDirectory(for: pattern, relativeTo: baseDirectory.standardizedFileURL.resolvingSymlinksInPath()) {
            ancestor = commonAncestor(of: ancestor, and: targetDir, fallback: ancestor)
        }
        return ancestor
    }

    private static func includeBaseDirectory(for pattern: String, relativeTo directory: URL) -> URL? {
        let absolute: String
        if pattern.hasPrefix("/") { absolute = pattern }
        else if pattern.hasPrefix("~") { absolute = (pattern as NSString).expandingTildeInPath }
        else { absolute = directory.path + "/" + pattern }
        let rawParts = absolute.split(separator: "/").map(String.init)
        var resolved: [String] = []
        let lastIndex = rawParts.count - 1
        for (index, part) in rawParts.enumerated() {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            if part.contains(where: { "*?[".contains($0) }) {
                break
            }
            if index == lastIndex {
                break
            }
            resolved.append(part)
        }
        guard !resolved.isEmpty else { return nil }
        return URL(fileURLWithPath: "/" + resolved.joined(separator: "/"), isDirectory: true).standardizedFileURL
    }

    private static func commonAncestor(of lhs: URL, and rhs: URL, fallback: URL) -> URL {
        let a = lhs.standardizedFileURL.path.split(separator: "/").map(String.init)
        let b = rhs.standardizedFileURL.path.split(separator: "/").map(String.init)
        var shared: [String] = []
        for (x, y) in zip(a, b) {
            if x == y { shared.append(x) } else { break }
        }
        // Avoid collapsing to filesystem root on malformed ../../../ paths.
        guard !shared.isEmpty else { return fallback }
        return URL(fileURLWithPath: "/" + shared.joined(separator: "/"), isDirectory: true).standardizedFileURL
    }

    /// Formats a user-facing folder trail (e.g. `iCloud Drive › Finances`).
    static func displayTrail(for url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        var segments: [String]
        let cloudMarker = "/Mobile Documents/com~apple~CloudDocs"
        if let range = path.range(of: cloudMarker) {
            let tail = String(path[range.upperBound...]).split(separator: "/").map(String.init)
            segments = ["iCloud Drive"] + tail
        } else if let docsRange = path.range(of: #"/Containers/Data/Application/[^/]+/Documents(?:/|$)"#, options: .regularExpression) {
            let tail = String(path[docsRange.upperBound...]).split(separator: "/").map(String.init)
            segments = ["On My iPhone"] + tail
        } else if let fpRange = path.range(of: "/File Provider Storage/") {
            segments = String(path[fpRange.upperBound...]).split(separator: "/").map(String.init)
        } else {
            let parts = path.split(separator: "/").map(String.init)
            segments = Array(parts.suffix(2))
        }
        if segments.isEmpty { return url.lastPathComponent.isEmpty ? path : url.lastPathComponent }
        if segments.count > 4 {
            segments = [segments[0], "…", segments[segments.count - 2], segments[segments.count - 1]]
        }
        return segments.joined(separator: " › ")
    }

    static func isPermissionError(_ error: Error) -> Bool {
        if let access = error as? LedgerAccessError {
            return access.isPermissionDenied
        }
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 8 {
            if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError) {
                return true
            }
            if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES)) {
                return true
            }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    fileprivate struct CachedFile: Sendable {
        let hash: Data
        let result: LedgerParseResult
    }

    struct Snapshot: Sendable {
        let document: LedgerDocument
        // In-memory only: content digests, not timestamps; no extra copy of private source bytes.
        let fingerprint: [String: Data]
        fileprivate let fileOrder: [String]
        fileprivate let parsedFiles: [String: CachedFile]
    }

    enum Change: Sendable {
        case append(path: String, text: String)
        case appendBalance(path: String, text: String)
        case appendEntries(path: String, entries: [String])
        case replace(source: LedgerSource, text: String)
        case delete(source: LedgerSource)
        case editBudget(LedgerBudgetEdit, expectedHash: Data? = nil)
        case appendPrices(path: String, lines: [String])
    }

    struct StagedImportWorkspace: Sendable {
        let rootURL: URL
        let configURL: URL

        func cleanup() {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }

    struct ImportDirItem: Identifiable, Hashable, Sendable {
        let relativePath: String
        let name: String
        let directory: String
        var id: String { relativePath }
    }

    static func load(folder: URL, rootPath: String = defaultRootName) throws -> LedgerDocument {
        try load(at: .folder(folder, rootPath: rootPath))
    }

    static func load(at location: Location) throws -> LedgerDocument {
        try withAccess(to: location.accessURL) { try loadDocument(at: location).document }
    }

    /// The app must not replace a complete ledger with a partial include tree.
    /// Legacy callers keep the notice-producing reader above.
    static func loadComplete(folder: URL, rootPath: String = defaultRootName, previous: Snapshot? = nil) throws -> Snapshot {
        try loadComplete(at: .folder(folder, rootPath: rootPath), previous: previous)
    }

    static func loadComplete(at location: Location, previous: Snapshot? = nil) throws -> Snapshot {
        try withAccess(to: location.accessURL) {
            do { return try loadDocument(at: location, requireComplete: true, previous: previous) }
            catch let needsFolder as LedgerNeedsFolderAccessError { throw needsFolder }
            catch { throw LedgerAccessError(error) }
        }
    }

    static func bookmark(for folder: URL) throws -> Data {
        try withAccess(to: folder) {
            #if os(macOS)
            try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            #else
            try folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            #endif
        }
    }

    static func resolve(_ bookmark: Data) throws -> (url: URL, stale: Bool) {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = .withoutUI
        #endif
        let url = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        return (url, stale)
    }

    @discardableResult
    static func save(_ change: Change, in folder: URL, document: LedgerDocument) throws -> LedgerDocument {
        try saveSnapshot(change, at: .folder(folder, rootPath: document.root), document: document, requireComplete: false).document
    }

    static func saveComplete(_ change: Change, in folder: URL, document: LedgerDocument, previous: Snapshot? = nil) throws -> Snapshot {
        try saveComplete(change, at: .folder(folder, rootPath: document.root), document: document, previous: previous)
    }

    static func saveComplete(_ change: Change, at location: Location, document: LedgerDocument, previous: Snapshot? = nil) throws -> Snapshot {
        try saveSnapshot(change, at: location, document: document, requireComplete: true, previous: previous)
    }

    private static func targetURL(for path: String, at location: Location) -> URL {
        if case .file(let fileURL) = location, path == location.rootPath {
            return fileURL
        }
        return location.baseURL.appendingPathComponent(path, isDirectory: false)
    }

    private static func saveSnapshot(_ change: Change, at location: Location, document: LedgerDocument,
                                     requireComplete: Bool, previous: Snapshot? = nil) throws -> Snapshot {
        let folder = location.baseURL
        return try withAccess(to: location.accessURL) {
            if case .editBudget(let edit, let expectedHash) = change {
                return try saveBudget(edit, expectedHash: expectedHash, at: location, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .appendPrices(let path, let lines) = change {
                return try savePrices(path: path, lines: lines, at: location, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .appendEntries(let path, let entries) = change {
                return try saveAppendedEntries(path: path, entries: entries, at: location, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .appendBalance(let path, let text) = change {
                return try saveBalanceAssertion(path: path, text: text, at: location, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .delete(let source) = change {
                return try deleteTransaction(source: source, at: location, document: document, requireComplete: requireComplete, previous: previous)
            }
            let path: String
            let text: String
            let original: LedgerSource?
            switch change {
            case .append(let file, let entry): (path, text, original) = (file, entry, nil)
            case .replace(let source, let entry): (path, text, original) = (source.path, entry, source)
            case .delete, .editBudget, .appendPrices, .appendEntries, .appendBalance: preconditionFailure("Handled above")
            }
            guard document.files.contains(path) else { throw LedgerFileError("This file is no longer in the ledger.") }
            let target = targetURL(for: path, at: location)
            guard inside(target, folder: folder) else { throw LedgerFileError("The file is outside the selected folder.") }
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
            let entry = Data(normalized.utf8)
            let parsed = Beancount.parse(entry, path: path)
            guard !normalized.contains("\0"), parsed.document.notices.isEmpty, parsed.document.transactions.count == 1,
                  parsed.document.transactions.first.map({ $0.postings.count >= 2 && $0.source?.bytes == 0..<entry.count }) == true else {
                throw LedgerFileError("Enter one valid Beancount transaction with at least two postings.")
            }
            let snapshot = try read(target)
            let output: Data
            let line: Int
            if let original {
                guard original.bytes.upperBound <= snapshot.count, snapshot[original.bytes] == original.original else {
                    throw LedgerFileError("The transaction changed on disk. Reload the ledger and open it again.")
                }
                let newline = original.original.suffix(2) == Data([13, 10]) ? "\r\n" : "\n"
                let trailing = original.original.last == 10 ? newline : ""
                let converted = normalized.replacingOccurrences(of: "\n", with: newline) + trailing
                var modified = snapshot
                modified.replaceSubrange(original.bytes, with: converted.utf8)
                output = modified
                line = original.line
            } else {
                let newline = snapshot.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
                let separator = snapshot.isEmpty ? "" : snapshot.last == 10 ? newline : newline + newline
                var appended = snapshot
                appended.append(contentsOf: (separator + normalized.replacingOccurrences(of: "\n", with: newline) + newline).utf8)
                output = appended
                line = snapshot.reduce(1) { $0 + ($1 == 10 ? 1 : 0) } + separator.filter(\.isNewline).count
            }
            // Book the candidate against the live ledger, not an isolated entry: omitted amounts
            // and lot reductions depend on the surrounding source files.
            let loaded = try loadDocument(at: location, override: (path, output), requireComplete: requireComplete, previous: previous)
            let candidate = loaded.document
            if let issue = candidate.notices.first(where: { $0.path == path && $0.line == line }) {
                throw LedgerFileError(issue.message.replacingOccurrences(of: "; transaction omitted", with: ""))
            }
            guard candidate.transactions.contains(where: { $0.source?.path == path && $0.source?.line == line }) else {
                throw LedgerFileError("This file is no longer included or the transaction could not be booked.")
            }
            try rejectNewNotices(before: document, after: candidate)
            try writeVerified(output, matching: snapshot, to: target, inside: folder)
            return loaded
        }
    }

    static func removingSourceRange(_ source: LedgerSource, from snapshot: Data) throws -> Data {
        guard source.bytes.upperBound <= snapshot.count, snapshot[source.bytes] == source.original else {
            throw LedgerFileError("The transaction changed on disk. Reload the ledger and open it again.")
        }
        var lo = source.bytes.lowerBound
        var hi = source.bytes.upperBound
        // Remove one adjacent blank separator line so deleting a transaction doesn't leave double blank lines.
        if hi + 1 < snapshot.count, snapshot[hi] == 13, snapshot[hi + 1] == 10 {
            hi += 2
        } else if hi < snapshot.count, snapshot[hi] == 10 {
            hi += 1
        } else if lo >= 3, snapshot[lo - 2] == 13, snapshot[lo - 1] == 10, snapshot[lo - 3] == 10 {
            lo -= 2
        } else if lo >= 2, snapshot[lo - 1] == 10, snapshot[lo - 2] == 10 {
            lo -= 1
        }
        var modified = snapshot
        modified.removeSubrange(lo..<hi)
        return modified
    }

    private static func deleteTransaction(source: LedgerSource, at location: Location,
                                          document: LedgerDocument, requireComplete: Bool,
                                          previous: Snapshot? = nil) throws -> Snapshot {
        let folder = location.baseURL
        let path = source.path
        guard document.files.contains(path) else { throw LedgerFileError("This file is no longer in the ledger.") }
        let target = targetURL(for: path, at: location)
        guard inside(target, folder: folder) else { throw LedgerFileError("The file is outside the selected folder.") }
        let snapshot = try read(target)
        let output = try removingSourceRange(source, from: snapshot)
        let loaded = try loadDocument(at: location, override: (path, output), requireComplete: requireComplete, previous: previous)
        try rejectNewNotices(before: document, after: loaded.document)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func saveAppendedEntries(path: String, entries: [String], at location: Location,
                                            document: LedgerDocument, requireComplete: Bool,
                                            previous: Snapshot? = nil) throws -> Snapshot {
        let folder = location.baseURL
        guard !entries.isEmpty else {
            return try loadDocument(at: location, requireComplete: requireComplete, previous: previous)
        }
        guard document.files.contains(path) else { throw LedgerFileError("This file is no longer in the ledger.") }
        let target = targetURL(for: path, at: location)
        guard inside(target, folder: folder) else { throw LedgerFileError("The file is outside the selected folder.") }

        var normalizedEntries: [String] = []
        var expectedTransactionCount = 0
        for raw in entries {
            let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
            guard !normalized.isEmpty, !normalized.contains("\0") else {
                throw LedgerFileError("One of the imported entries is empty or invalid.")
            }
            let entryData = Data(normalized.utf8)
            let parsed = Beancount.parse(entryData, path: path)
            let hasValidTx = parsed.document.transactions.count == 1
                && parsed.document.transactions.first.map({ $0.postings.count >= 2 && $0.source?.bytes == 0..<entryData.count }) == true
            let hasValidDirective = !parsed.checks.isEmpty || !parsed.document.notes.isEmpty || !parsed.document.prices.isEmpty
            guard parsed.document.notices.isEmpty, hasValidTx || hasValidDirective else {
                let reason = parsed.document.notices.first?.message ?? "Invalid Beancount directive."
                throw LedgerFileError("Imported entry could not be parsed: \(reason)")
            }
            if hasValidTx { expectedTransactionCount += 1 }
            normalizedEntries.append(normalized)
        }

        let snapshot = try read(target)
        let newline = snapshot.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
        let separator = snapshot.isEmpty ? "" : snapshot.last == 10 ? newline : newline + newline
        let startLine = snapshot.reduce(1) { $0 + ($1 == 10 ? 1 : 0) } + separator.filter(\.isNewline).count
        let joined = normalizedEntries.joined(separator: "\n\n").replacingOccurrences(of: "\n", with: newline)
        var output = snapshot
        output.append(contentsOf: (separator + joined + newline).utf8)

        let loaded = try loadDocument(at: location, override: (path, output), requireComplete: requireComplete, previous: previous)
        let candidate = loaded.document
        if let issue = candidate.notices.first(where: { $0.path == path && $0.line >= startLine }) {
            throw LedgerFileError(issue.message.replacingOccurrences(of: "; transaction omitted", with: ""))
        }
        let bookedNewTxns = candidate.transactions.filter { $0.source?.path == path && ($0.source?.line ?? 0) >= startLine }.count
        guard bookedNewTxns == expectedTransactionCount else {
            throw LedgerFileError("One or more imported transactions could not be booked.")
        }
        try rejectNewNotices(before: document, after: candidate)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func saveBalanceAssertion(path: String, text: String, at location: Location,
                                             document: LedgerDocument, requireComplete: Bool,
                                             previous: Snapshot? = nil) throws -> Snapshot {
        let folder = location.baseURL
        guard document.files.contains(path) else { throw LedgerFileError("This file is no longer in the ledger.") }
        let target = targetURL(for: path, at: location)
        guard inside(target, folder: folder) else { throw LedgerFileError("The file is outside the selected folder.") }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
        guard !normalized.isEmpty, !normalized.contains("\n"), !normalized.contains("\0") else {
            throw LedgerFileError("Enter one valid Beancount balance assertion.")
        }
        let parsed = Beancount.parse(Data(normalized.utf8), path: path)
        guard parsed.document.notices.isEmpty, parsed.document.transactions.isEmpty,
              parsed.checks.count == 1, case .balance = parsed.checks[0].kind else {
            throw LedgerFileError("Enter one valid Beancount balance assertion.")
        }
        let snapshot = try read(target)
        let newline = snapshot.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
        let separator = snapshot.isEmpty ? "" : snapshot.last == 10 ? newline : newline + newline
        var output = snapshot
        output.append(contentsOf: (separator + normalized + newline).utf8)
        let line = snapshot.reduce(1) { $0 + ($1 == 10 ? 1 : 0) } + separator.filter(\.isNewline).count

        let loaded = try loadDocument(at: location, override: (path, output), requireComplete: requireComplete, previous: previous)
        let candidate = loaded.document
        guard let assertion = candidate.balanceAssertions.first(where: { $0.path == path && $0.line == line }) else {
            if let issue = candidate.notices.first(where: { $0.path == path && $0.line == line }) {
                throw LedgerFileError(issue.message)
            }
            throw LedgerFileError("This file is no longer included or the balance assertion could not be added.")
        }
        // A failing balance assertion legitimately produces a mismatch notice at its own line;
        // still reject any unexpected new notices elsewhere in the ledger.
        var filteredCandidate = candidate
        if !assertion.passed {
            filteredCandidate.notices.removeAll { $0.path == path && $0.line == line }
        }
        try rejectNewNotices(before: document, after: filteredCandidate)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func savePrices(path: String, lines: [String], at location: Location,
                                   document: LedgerDocument, requireComplete: Bool,
                                   previous: Snapshot? = nil) throws -> Snapshot {
        struct PriceKey: Hashable {
            var date: Date
            var currency: String
            var quote: String
        }
        let folder = location.baseURL
        guard document.files.contains(path) else { throw LedgerFileError("This prices file is no longer in the ledger.") }
        let target = targetURL(for: path, at: location)
        guard inside(target, folder: folder) else { throw LedgerFileError("The prices file is outside the selected folder.") }
        var validated: [(key: PriceKey, line: String)] = []
        for raw in lines {
            let clean = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
            guard !clean.isEmpty, !clean.contains("\n"), !clean.contains("\0") else {
                throw LedgerFileError("Invalid price directive.")
            }
            let parsed = Beancount.parse(Data(clean.utf8), path: path)
            guard parsed.document.notices.isEmpty, parsed.document.transactions.isEmpty,
                  parsed.document.prices.count == 1, let price = parsed.document.prices.first else {
                throw LedgerFileError("Invalid price directive.")
            }
            validated.append((PriceKey(date: price.date, currency: price.currency, quote: price.quote.currency), clean))
        }
        let snapshot = try read(target)
        var existingKeys = Set(Beancount.parse(snapshot, path: path).document.prices.map {
            PriceKey(date: $0.date, currency: $0.currency, quote: $0.quote.currency)
        })
        var toAppend: [String] = []
        for item in validated where existingKeys.insert(item.key).inserted {
            toAppend.append(item.line)
        }
        if toAppend.isEmpty {
            return try loadDocument(at: location, requireComplete: requireComplete, previous: previous)
        }
        let newline = snapshot.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
        let prefix = snapshot.isEmpty || snapshot.last == 10 ? "" : newline
        var output = snapshot
        output.append(contentsOf: (prefix + toAppend.joined(separator: newline) + newline).utf8)
        let loaded = try loadDocument(at: location, override: (path, output), requireComplete: requireComplete, previous: previous)
        try rejectNewNotices(before: document, after: loaded.document)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func saveBudget(_ edit: LedgerBudgetEdit, expectedHash: Data?, at location: Location,
                                   document: LedgerDocument, requireComplete: Bool,
                                   previous: Snapshot? = nil) throws -> Snapshot {
        let folder = location.baseURL
        let path = edit.path
        guard document.files.contains(path) else { throw LedgerFileError("This budget file is no longer in the ledger.") }
        let target = targetURL(for: path, at: location)
        guard inside(target, folder: folder) else { throw LedgerFileError("The budget file is outside the selected folder.") }
        let snapshot = try read(target)
        if let expectedHash, Data(SHA256.hash(data: snapshot)) != expectedHash {
            throw LedgerFileError("The budget file changed on disk. Reload the ledger and try again.")
        }
        let output = try LedgerBudgetEditor.apply(edit, to: snapshot, format: document.presentation.format)
        guard String(data: output, encoding: .utf8) != nil, !output.contains(0) else {
            throw LedgerFileError("Could not encode updated budget file.")
        }
        let loaded = try loadDocument(at: location, override: (path, output), requireComplete: requireComplete, previous: previous)
        let candidate = loaded.document
        try rejectNewNotices(before: document, after: candidate)
        let checkDate = max(LedgerDates.calendar.startOfDay(for: .now), edit.month.firstDay)
        try rejectNewBudgetErrors(before: document, after: candidate, today: checkDate)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func rejectNewNotices(before document: LedgerDocument, after candidate: LedgerDocument) throws {
        // Reject new errors elsewhere, for example a later sale depending on a lot
        // that this edit changed. Ignore line shifts of existing notices.
        let existing = document.notices.reduce(into: [String: Int]()) { $0[$1.path + "\0" + $1.message, default: 0] += 1 }
        var seen: [String: Int] = [:]
        for issue in candidate.notices {
            let key = issue.path + "\0" + issue.message
            seen[key, default: 0] += 1
            if seen[key, default: 0] > existing[key, default: 0] {
                throw LedgerFileError("\(issue.location) · \(issue.message)")
            }
        }
    }

    private static func rejectNewBudgetErrors(before document: LedgerDocument, after candidate: LedgerDocument, today: Date) throws {
        let previous = LedgerBudget.build(document: document, today: today).errors
            .reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let next = LedgerBudget.build(document: candidate, today: today).errors
        var seen: [String: Int] = [:]
        for error in next {
            seen[error, default: 0] += 1
            if seen[error, default: 0] > previous[error, default: 0] {
                throw LedgerFileError(error)
            }
        }
    }

    private static func writeVerified(_ output: Data, matching snapshot: Data, to target: URL, inside folder: URL) throws {
        try coordinateWrite(target) { url in
            guard inside(url, folder: folder) else {
                throw LedgerFileError("The file changed on disk. Reload the ledger and try again.")
            }
            let current: Data
            do { current = try Data(contentsOf: url) }
            catch { throw LedgerAccessError(error) }
            guard current == snapshot else {
                throw LedgerFileError("The file changed on disk. Reload the ledger and try again.")
            }
            do { try output.write(to: url, options: .atomic) }
            catch { throw LedgerAccessError(error) }
        }
    }

    private struct SendableMutBuffer<T>: @unchecked Sendable {
        let base: UnsafeMutablePointer<T>
    }

    private struct FolderBoundary: Sendable {
        let base: URL
        let prefix: String
        let canonicalRoot: String
        let canonicalPrefix: String

        init(_ folder: URL) {
            let base = folder.standardizedFileURL
            let canonicalRoot = base.resolvingSymlinksInPath().path
            self.base = base
            self.prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
            self.canonicalRoot = canonicalRoot
            self.canonicalPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        }

        @inline(__always)
        func containsResolved(_ resolvedPath: String) -> Bool {
            resolvedPath == canonicalRoot || resolvedPath.hasPrefix(canonicalPrefix)
        }

        @inline(__always)
        func contains(_ url: URL) -> Bool {
            containsResolved(url.standardizedFileURL.resolvingSymlinksInPath().path)
        }
    }

    private enum ExpandedInclude: Sendable {
        case matches(line: Int, urls: [URL])
        case failure(line: Int, error: Error)
    }

    private enum LoadedWaveFile: Sendable {
        case ok(path: String, hash: Data, result: LedgerParseResult, includes: [ExpandedInclude])
        case failure(path: String, error: Error)
    }

    private static func loadDocument(at location: Location, override: (path: String, data: Data)? = nil,
                                     requireComplete: Bool = false, previous: Snapshot? = nil) throws -> Snapshot {
        let boundary = FolderBoundary(location.baseURL)
        let base = boundary.base
        let prefix = boundary.prefix
        let requestedRoot = location.rootPath
        let rootURL: URL
        let originalRootFile: URL?
        switch location {
        case .folder(_, _):
            rootURL = base.appendingPathComponent(requestedRoot, isDirectory: false).standardizedFileURL
            originalRootFile = nil
        case .file(let fileURL):
            rootURL = fileURL.standardizedFileURL
            originalRootFile = fileURL
        }
        guard rootURL.path.hasPrefix(prefix), boundary.contains(rootURL) else {
            throw LedgerOutsideFolderError("The primary ledger file is outside the selected folder.")
        }
        let rootPath = String(rootURL.path.dropFirst(prefix.count))
        guard !rootPath.isEmpty else {
            throw LedgerFileError("Choose a primary Beancount file.")
        }

        // Preserve the original security-scoped file URL when reading the root in single-file mode.
        @inline(__always)
        func coordinateURL(for stdURL: URL, path: String) -> URL {
            if let originalRootFile, path == rootPath { return originalRootFile }
            return stdURL
        }

        // When refreshing or saving against a previous snapshot, expand previously cached includes
        // once and read + SHA-256 hash all candidate files in ONE batched NSFileCoordinator call.
        var prefetched: [String: Result<(data: Data, hash: Data), Error>] = [:]
        var prefetchedExpansions: [String: [ExpandedInclude]] = [:]
        var resolvedIdentityCache: [String: String] = [:]

        @inline(__always)
        func resolveIdentity(_ stdURL: URL) -> String {
            let key = stdURL.path
            if let cached = resolvedIdentityCache[key] { return cached }
            let resolved = stdURL.resolvingSymlinksInPath().path
            resolvedIdentityCache[key] = resolved
            return resolved
        }

        if let previous {
            var prefetchPaths: [String] = []
            var prefetchURLs: [URL] = []
            var seenPrefetch: Set<String> = []
            var dfsExpectedOrder: [String] = []
            var dfsExpectedVisited: Set<String> = []
            var canFastReuse = (override == nil)

            func enqueuePrefetch(_ url: URL) -> String? {
                let std = url.standardizedFileURL
                guard std.path.hasPrefix(prefix) else { return nil }
                let resolved = resolveIdentity(std)
                guard boundary.containsResolved(resolved) else { return nil }
                let rel = String(std.path.dropFirst(prefix.count))
                if override?.path != rel, seenPrefetch.insert(rel).inserted {
                    prefetchPaths.append(rel)
                    prefetchURLs.append(coordinateURL(for: std, path: rel))
                }
                return resolved
            }

            func predictDFS(_ url: URL) {
                let std = url.standardizedFileURL
                guard std.path.hasPrefix(prefix) else { canFastReuse = false; return }
                let identity = resolveIdentity(std)
                guard boundary.containsResolved(identity) else { canFastReuse = false; return }
                guard dfsExpectedVisited.insert(identity).inserted else { return }
                let rel = String(std.path.dropFirst(prefix.count))
                dfsExpectedOrder.append(rel)
                if override?.path != rel, seenPrefetch.insert(rel).inserted {
                    prefetchPaths.append(rel)
                    prefetchURLs.append(coordinateURL(for: std, path: rel))
                }
                guard let cached = previous.parsedFiles[rel] else {
                    canFastReuse = false
                    return
                }
                if !cached.result.includes.isEmpty {
                    var expandedList: [ExpandedInclude] = []
                    expandedList.reserveCapacity(cached.result.includes.count)
                    let dir = std.deletingLastPathComponent()
                    for inc in cached.result.includes {
                        do {
                            let matches = try expand(inc.path, from: dir, boundary: boundary, requireComplete: requireComplete)
                            guard !matches.isEmpty else { throw LedgerFileError("No file matches \(inc.path).") }
                            expandedList.append(.matches(line: inc.line, urls: matches))
                            for match in matches { predictDFS(match) }
                        } catch {
                            canFastReuse = false
                            expandedList.append(.failure(line: inc.line, error: error))
                        }
                    }
                    prefetchedExpansions[rel] = expandedList
                } else {
                    prefetchedExpansions[rel] = []
                }
            }

            predictDFS(rootURL)
            // Ensure any remaining previously-known paths are also prefetched in the single batch.
            for rel in previous.fileOrder where !seenPrefetch.contains(rel) && override?.path != rel {
                _ = enqueuePrefetch(base.appendingPathComponent(rel, isDirectory: false))
            }

            if !prefetchURLs.isEmpty {
                let batch = readBatchWithHashes(prefetchURLs)
                prefetched.reserveCapacity(prefetchPaths.count)
                for i in prefetchPaths.indices {
                    prefetched[prefetchPaths[i]] = batch[i]
                }
            }

            // Ultra-fast unchanged refresh path: if every expected file in DFS order matched its
            // exact SHA-256 content hash and no include changed, return `previous` directly.
            if canFastReuse && dfsExpectedOrder == previous.fileOrder {
                var allHashesMatch = true
                for rel in dfsExpectedOrder {
                    guard case .success(let item) = prefetched[rel],
                          previous.fingerprint[rel] == item.hash else {
                        allHashesMatch = false
                        break
                    }
                }
                if allHashesMatch {
                    return previous
                }
            }
        }

        // Wave-batched reading and parallel multi-core parsing.
        // Every wave reads newly discovered files in one NSFileCoordinator batch and hashes/parses
        // them concurrently across CPU cores, reusing cached parse results whenever SHA-256 matches.
        var loadedByIdentity: [String: LoadedWaveFile] = [:]
        var wave: [URL] = [rootURL]
        let previousParsed = previous?.parsedFiles ?? [:]
        let cachedExpansionsSnapshot = prefetchedExpansions
        var waveIndex = 0

        struct WaveTask: Sendable {
            let url: URL
            let path: String
            let identity: String
            let preset: Result<(data: Data, hash: Data), Error>?
        }

        while !wave.isEmpty {
            var tasks: [WaveTask] = []
            var seenInWave: Set<String> = []
            var needReadIndices: [Int] = []
            var needReadURLs: [URL] = []

            for rawURL in wave {
                let std = rawURL.standardizedFileURL
                guard std.path.hasPrefix(prefix) else { continue }
                let identity = resolveIdentity(std)
                guard boundary.containsResolved(identity) else { continue }
                guard loadedByIdentity[identity] == nil, seenInWave.insert(identity).inserted else { continue }
                let rel = String(std.path.dropFirst(prefix.count))
                let preset: Result<(data: Data, hash: Data), Error>?
                if let override, override.path == rel {
                    preset = .success((override.data, Data(SHA256.hash(data: override.data))))
                } else if let cachedRead = prefetched[rel] {
                    preset = cachedRead
                } else {
                    preset = nil
                }
                let taskIdx = tasks.count
                tasks.append(WaveTask(url: std, path: rel, identity: identity, preset: preset))
                if preset == nil {
                    needReadIndices.append(taskIdx)
                    needReadURLs.append(coordinateURL(for: std, path: rel))
                }
            }

            guard !tasks.isEmpty else { break }

            var readResults = tasks.map(\.preset)
            if !needReadURLs.isEmpty {
                let batch = readBatchWithHashes(needReadURLs)
                for (offset, taskIdx) in needReadIndices.enumerated() {
                    readResults[taskIdx] = batch[offset]
                }
            }

            let finalTasks = tasks
            let finalReads = readResults
            let taskCount = finalTasks.count

            // Fast preflight for single-file opens: scan `include "..."` lines without running a
            // full Beancount parse so multi-megabyte ledgers prompt for folder access immediately.
            if waveIndex == 0, taskCount == 1, previous == nil, let singleFile = originalRootFile,
               case .success(let item) = finalReads[0] {
                let scannedIncludes = scanIncludePatterns(item.data)
                if !scannedIncludes.isEmpty {
                    let neededFolder = requiredFolder(for: singleFile, includePatterns: scannedIncludes)
                    let escapesBase = scannedIncludes.contains { pattern in
                        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                        let absolute: String
                        if trimmed.hasPrefix("/") { absolute = trimmed }
                        else if trimmed.hasPrefix("~") { absolute = (trimmed as NSString).expandingTildeInPath }
                        else { absolute = base.path + "/" + trimmed }
                        let std = URL(fileURLWithPath: absolute).standardizedFileURL
                        return !std.path.hasPrefix(prefix) || !boundary.contains(std)
                    }
                    if escapesBase {
                        throw LedgerNeedsFolderAccessError(
                            file: singleFile,
                            folder: neededFolder,
                            includes: scannedIncludes,
                            includeCount: scannedIncludes.count
                        )
                    }
                    do {
                        _ = try coordinatedDirectoryContents(at: base)
                    } catch {
                        if isPermissionError(error) {
                            throw LedgerNeedsFolderAccessError(
                                file: singleFile,
                                folder: neededFolder,
                                includes: scannedIncludes,
                                includeCount: scannedIncludes.count
                            )
                        }
                    }
                }
            }

            let outPtr = UnsafeMutablePointer<LoadedWaveFile?>.allocate(capacity: taskCount)
            outPtr.initialize(repeating: nil, count: taskCount)
            defer {
                outPtr.deinitialize(count: taskCount)
                outPtr.deallocate()
            }
            let outBox = SendableMutBuffer(base: outPtr)

            @Sendable func processTask(_ i: Int) {
                let task = finalTasks[i]
                let dataResult = finalReads[i] ?? .failure(LedgerFileError("The file is unavailable."))
                switch dataResult {
                case .failure(let error):
                    outBox.base[i] = .failure(path: task.path, error: error)
                case .success(let item):
                    let bytes = item.data
                    let hash = item.hash
                    let parsed: LedgerParseResult
                    let reusedCachedParse: Bool
                    if let cached = previousParsed[task.path], cached.hash == hash {
                        parsed = cached.result
                        reusedCachedParse = true
                    } else {
                        guard isValidUTF8(bytes) else {
                            outBox.base[i] = .failure(path: task.path, error: LedgerFileError("File is not UTF-8."))
                            return
                        }
                        parsed = Beancount.parse(bytes, path: task.path)
                        reusedCachedParse = false
                    }
                    let expanded: [ExpandedInclude]
                    if reusedCachedParse, let preExpanded = cachedExpansionsSnapshot[task.path] {
                        expanded = preExpanded
                    } else if !parsed.includes.isEmpty {
                        var list: [ExpandedInclude] = []
                        list.reserveCapacity(parsed.includes.count)
                        let dir = task.url.deletingLastPathComponent()
                        for entry in parsed.includes {
                            do {
                                let matches = try expand(entry.path, from: dir, boundary: boundary, requireComplete: requireComplete)
                                guard !matches.isEmpty else { throw LedgerFileError("No file matches \(entry.path).") }
                                list.append(.matches(line: entry.line, urls: matches))
                            } catch {
                                list.append(.failure(line: entry.line, error: error))
                            }
                        }
                        expanded = list
                    } else {
                        expanded = []
                    }
                    outBox.base[i] = .ok(path: task.path, hash: hash, result: parsed, includes: expanded)
                }
            }

            if taskCount == 1 {
                processTask(0)
            } else {
                DispatchQueue.concurrentPerform(iterations: taskCount, execute: processTask)
            }

            // When opened as a single file (without an explicit folder grant), if the primary file
            // contains include directives we check whether its parent folder is readable or whether
            // any include points outside it. That lets iOS ask once for the exact folder needed
            // instead of failing obscurely inside NSFileCoordinator.
            if waveIndex == 0, let singleFile = originalRootFile,
               let rootOutcome = outPtr[0], case .ok(_, _, let rootParsed, let rootIncludes) = rootOutcome,
               !rootParsed.includes.isEmpty {
                let includePatterns = rootParsed.includes.map(\.path)
                let neededFolder = requiredFolder(for: singleFile, includePatterns: includePatterns)
                for inc in rootIncludes {
                    if case .failure(_, let error) = inc {
                        if error is LedgerOutsideFolderError {
                            throw LedgerNeedsFolderAccessError(
                                file: singleFile,
                                folder: neededFolder,
                                includes: includePatterns,
                                includeCount: includePatterns.count
                            )
                        }
                        if isPermissionError(error) {
                            throw LedgerNeedsFolderAccessError(
                                file: singleFile,
                                folder: neededFolder,
                                includes: includePatterns,
                                includeCount: includePatterns.count
                            )
                        }
                    }
                }
                do {
                    _ = try coordinatedDirectoryContents(at: base)
                } catch {
                    if isPermissionError(error) {
                        throw LedgerNeedsFolderAccessError(
                            file: singleFile,
                            folder: neededFolder,
                            includes: includePatterns,
                            includeCount: includePatterns.count
                        )
                    }
                }
            }

            var nextWave: [URL] = []
            for i in 0 ..< taskCount {
                let task = tasks[i]
                guard let outcome = outPtr[i] else { continue }
                loadedByIdentity[task.identity] = outcome
                if case .ok(_, _, _, let includes) = outcome {
                    for inc in includes {
                        if case .matches(_, let urls) = inc {
                            nextWave.append(contentsOf: urls)
                        }
                    }
                }
            }
            wave = nextWave
            waveIndex += 1
        }

        // Exact DFS pre-order traversal to preserve deterministic file order, tie-breaking,
        // error reporting, and fast unchanged-snapshot reuse.
        enum DFSEvent {
            case file(path: String, referringPath: String?, hash: Data, result: LedgerParseResult)
            case notice(path: String, line: Int, message: String)
        }

        var events: [DFSEvent] = []
        var visited: Set<String> = []
        var fingerprint: [String: Data] = [:]
        var fileOrder: [String] = []
        var parsedFiles: [String: CachedFile] = [:]
        var allMatchedPrevious = (previous != nil)
        let prevOrder = previous?.fileOrder ?? []
        let prevFingerprint = previous?.fingerprint ?? [:]

        var rootIncludePatterns: [String] = []
        if let rootOutcome = loadedByIdentity[resolveIdentity(rootURL)],
           case .ok(_, _, let rootParsed, _) = rootOutcome {
            rootIncludePatterns = rootParsed.includes.map(\.path)
        }

        func walkDFS(_ file: URL, referringPath: String? = nil, line: Int = 0) throws {
            let std = file.standardizedFileURL
            let identity = resolveIdentity(std)
            guard boundary.containsResolved(identity), std.path.hasPrefix(prefix) else {
                if let singleFile = originalRootFile, referringPath != nil {
                    throw LedgerNeedsFolderAccessError(
                        file: singleFile,
                        includes: rootIncludePatterns,
                        includeCount: rootIncludePatterns.count
                    )
                }
                throw LedgerOutsideFolderError("Includes must be inside the selected folder.")
            }
            let path = String(std.path.dropFirst(prefix.count))
            guard visited.insert(identity).inserted else { return }
            guard let outcome = loadedByIdentity[identity] else {
                let err = LedgerFileError("The file is unavailable.")
                if requireComplete { throw LedgerAccessError(err) }
                if let referringPath {
                    allMatchedPrevious = false
                    events.append(.notice(path: referringPath, line: line, message: "Could not read \(path): \(err.localizedDescription)"))
                    return
                } else {
                    throw LedgerFileError("Could not open \(path).\n\n\(err.localizedDescription)")
                }
            }
            switch outcome {
            case .failure(_, let error):
                if let singleFile = originalRootFile, referringPath != nil, isPermissionError(error) {
                    throw LedgerNeedsFolderAccessError(
                        file: singleFile,
                        includes: rootIncludePatterns,
                        includeCount: rootIncludePatterns.count
                    )
                }
                if requireComplete { throw LedgerAccessError(error) }
                if let referringPath {
                    allMatchedPrevious = false
                    events.append(.notice(path: referringPath, line: line, message: "Could not read \(path): \(error.localizedDescription)"))
                } else {
                    throw LedgerFileError("Could not open \(path).\n\n\(error.localizedDescription)")
                }
            case .ok(_, let hash, let parsed, let includes):
                if allMatchedPrevious {
                    let idx = fileOrder.count
                    if idx >= prevOrder.count || prevOrder[idx] != path || prevFingerprint[path] != hash {
                        allMatchedPrevious = false
                    }
                }
                fileOrder.append(path)
                fingerprint[path] = hash
                parsedFiles[path] = CachedFile(hash: hash, result: parsed)
                events.append(.file(path: path, referringPath: referringPath, hash: hash, result: parsed))
                for inc in includes {
                    switch inc {
                    case .failure(let incLine, let error):
                        if let singleFile = originalRootFile, error is LedgerOutsideFolderError || isPermissionError(error) {
                            let targetFolder: URL
                            if let outside = error as? LedgerOutsideFolderError,
                               let pattern = outside.pattern,
                               let dir = outside.baseDirectory {
                                targetFolder = requiredFolder(covering: base, file: singleFile, pattern: pattern, baseDirectory: dir)
                            } else {
                                targetFolder = requiredFolder(for: singleFile, includePatterns: rootIncludePatterns)
                            }
                            throw LedgerNeedsFolderAccessError(
                                file: singleFile,
                                folder: targetFolder,
                                includes: rootIncludePatterns,
                                includeCount: rootIncludePatterns.count
                            )
                        }
                        if requireComplete { throw LedgerAccessError(error) }
                        allMatchedPrevious = false
                        events.append(.notice(path: path, line: incLine, message: error.localizedDescription))
                    case .matches(let incLine, let urls):
                        for match in urls {
                            do {
                                try walkDFS(match, referringPath: path, line: incLine)
                            } catch let needsFolder as LedgerNeedsFolderAccessError {
                                throw needsFolder
                            } catch {
                                if requireComplete { throw LedgerAccessError(error) }
                                allMatchedPrevious = false
                                events.append(.notice(path: path, line: incLine, message: error.localizedDescription))
                            }
                        }
                    }
                }
            }
        }

        do {
            try walkDFS(rootURL)
        } catch let needsFolder as LedgerNeedsFolderAccessError {
            throw needsFolder
        } catch {
            if requireComplete { throw LedgerAccessError(error) }
            throw error
        }

        // Fast path: every file, its SHA-256 content hash, and the include order matched `previous`.
        // Skip merging and rebooking completely.
        if allMatchedPrevious, let previous, fileOrder.count == prevOrder.count, previous.fingerprint == fingerprint {
            return previous
        }

        // Merge parsed fragments in exact DFS pre-order with pre-reserved capacities.
        var document = LedgerDocument()
        document.root = rootPath
        var checks: [LedgerCheck] = []
        var totalTxns = 0
        var totalPrices = 0
        var totalChecks = 0
        for event in events {
            if case .file(_, _, _, let parsed) = event {
                totalTxns += parsed.document.transactions.count
                totalPrices += parsed.document.prices.count
                totalChecks += parsed.checks.count
            }
        }
        document.files.reserveCapacity(fileOrder.count)
        document.transactions.reserveCapacity(totalTxns)
        document.prices.reserveCapacity(totalPrices)
        checks.reserveCapacity(totalChecks)

        for event in events {
            switch event {
            case .notice(let noticePath, let noticeLine, let message):
                document.notices.append(.init(path: noticePath, line: noticeLine, message: message))
            case .file(let path, let referringPath, _, let parsed):
                document.files.append(path)
                document.transactions.append(contentsOf: parsed.document.transactions)
                if !parsed.document.notes.isEmpty { document.notes.append(contentsOf: parsed.document.notes) }
                if !parsed.document.prices.isEmpty { document.prices.append(contentsOf: parsed.document.prices) }
                if let cfg = parsed.document.importSettings.importConfig {
                    document.importSettings.importConfig = cfg
                }
                for dir in parsed.document.importSettings.importDirs where !document.importSettings.importDirs.contains(dir) {
                    document.importSettings.importDirs.append(dir)
                }
                for file in parsed.document.priceFiles where !document.priceFiles.contains(file) {
                    document.priceFiles.append(file)
                }
                if !parsed.document.commodityPrices.isEmpty {
                    document.commodityPrices.merge(parsed.document.commodityPrices) { _, newer in newer }
                }
                document.datedEntries.formUnion(parsed.document.datedEntries)
                if !parsed.document.notices.isEmpty { document.notices.append(contentsOf: parsed.document.notices) }
                if !parsed.checks.isEmpty { checks.append(contentsOf: parsed.checks) }
                for (name, account) in parsed.document.accounts {
                    if let existing = document.accounts[name] {
                        document.accounts[name] = LedgerAccount(
                            name: name,
                            opened: existing.opened ?? account.opened,
                            closed: existing.closed ?? account.closed,
                            currencies: existing.currencies.isEmpty ? account.currencies : existing.currencies,
                            booking: existing.booking ?? account.booking
                        )
                    } else {
                        document.accounts[name] = account
                    }
                }
                for currency in parsed.document.operatingCurrencies where !document.operatingCurrencies.contains(currency) {
                    document.operatingCurrencies.append(currency)
                }
                if !parsed.document.roots.isEmpty {
                    document.roots.merge(parsed.document.roots) { current, _ in current }
                }
                if referringPath == nil {
                    document.booking = parsed.document.booking
                } else {
                    document.booking.implicitPrices = document.booking.implicitPrices || parsed.document.booking.implicitPrices
                    if !parsed.document.booking.autoOpenParents.isEmpty {
                        document.booking.autoOpenParents.formUnion(parsed.document.booking.autoOpenParents)
                    }
                }
                if !parsed.document.presentation.format.places.isEmpty {
                    document.presentation.format.places.merge(parsed.document.presentation.format.places) { original, _ in original }
                }
                if !parsed.document.presentation.collapsePatterns.isEmpty {
                    document.presentation.collapsePatterns.append(contentsOf: parsed.document.presentation.collapsePatterns)
                }
                if !parsed.document.presentation.collapseMetadata.isEmpty {
                    document.presentation.collapseMetadata.merge(parsed.document.presentation.collapseMetadata) { original, _ in original }
                }
                document.presentation.format.localeIdentifier = document.presentation.format.localeIdentifier ?? parsed.document.presentation.format.localeIdentifier
                if referringPath == nil { document.presentation.showClosed = parsed.document.presentation.showClosed }
                if !parsed.document.acb.accountRoots.isEmpty { document.acb.accountRoots.formUnion(parsed.document.acb.accountRoots) }
                if !parsed.document.acb.residencyDates.isEmpty { document.acb.residencyDates.formUnion(parsed.document.acb.residencyDates) }
                if !parsed.document.acb.openingValues.isEmpty { document.acb.openingValues.append(contentsOf: parsed.document.acb.openingValues) }
                if parsed.document.budget.isConfigured || !parsed.document.budget.files.isEmpty || !parsed.document.budget.currencies.isEmpty
                    || !parsed.document.budget.ignoreAccounts.isEmpty || !parsed.document.budget.incomeAccounts.isEmpty
                    || !parsed.document.budget.mappings.isEmpty || parsed.document.budget.monthsAhead != nil
                    || parsed.document.budget.allowNegativeRollover != nil || parsed.document.budget.includeStartingBalance != nil {
                    document.budget.merge(parsed.document.budget)
                }
            }
        }

        LedgerBooking.finish(&document, checks: checks)
        return Snapshot(document: document, fingerprint: fingerprint, fileOrder: fileOrder, parsedFiles: parsedFiles)
    }

    private static func expand(_ pattern: String, from directory: URL, boundary: FolderBoundary, requireComplete: Bool) throws -> [URL] {
        let folder = boundary.base
        let absolute: String
        if pattern.hasPrefix("/") { absolute = pattern }
        else if pattern.hasPrefix("~") { absolute = (pattern as NSString).expandingTildeInPath }
        else { absolute = directory.path + "/" + pattern }
        let prefix = boundary.prefix
        guard absolute.hasPrefix(prefix) else {
            throw LedgerOutsideFolderError("Include is outside the selected folder: \(pattern).", pattern: pattern, baseDirectory: directory)
        }
        let components = absolute.dropFirst(prefix.count).split(separator: "/").map(String.init)
        let fileManager = FileManager.default
        var globVisited: Set<String> = []

        func walk(_ current: URL, at index: Int) throws -> [URL] {
            guard boundary.contains(current) else {
                throw LedgerOutsideFolderError("Include is outside the selected folder: \(pattern).", pattern: pattern, baseDirectory: directory)
            }
            if index == components.count {
                let isDirectory = (try? current.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                return isDirectory ? [] : [current]
            }
            let part = components[index]
            if part == "." { return try walk(current, at: index + 1) }
            if part == ".." { return try walk(current.deletingLastPathComponent(), at: index + 1) }
            if part == "**", index < components.count - 1 {
                let key = "\(index):\(current.resolvingSymlinksInPath().path)"
                guard globVisited.insert(key).inserted else { return [] }
                var matches = try walk(current, at: index + 1)
                let children = try fileManager.contentsOfDirectory(at: current, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
                for child in children {
                    let properties = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if properties.isDirectory == true && properties.isSymbolicLink != true {
                        matches += try walk(child, at: index)
                    }
                }
                return matches
            }
            if part.contains(where: { "*?[".contains($0) }) {
                let children = try fileManager.contentsOfDirectory(at: current, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return try children.filter { child in
                    guard fnmatch(part, child.lastPathComponent, FNM_PERIOD) == 0 else { return false }
                    if index == components.count - 1 { return true }
                    if requireComplete { return try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
                    return (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }.flatMap { try walk($0, at: index + 1) }
            }
            let next = current.appendingPathComponent(part, isDirectory: index < components.count - 1)
            // Let coordinated reads materialize Files/iCloud placeholders for exact includes.
            if !globVisited.isEmpty, index == components.count - 1, !fileManager.fileExists(atPath: next.path) { return [] }
            return try walk(next, at: index + 1)
        }
        guard !components.isEmpty else { return [] }
        return try walk(folder, at: 0).sorted { $0.path < $1.path }
    }

    static func stageImportWorkspace(folder: URL, configRelativePath: String, rootPath: String = defaultRootName) throws -> StagedImportWorkspace {
        try withAccess(to: folder) {
            let base = folder.standardizedFileURL
            let trimmedConfig = configRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedConfig.isEmpty else {
                throw LedgerFileError("No Fava import_config option is configured in your ledger.")
            }
            let rootDir = base.appendingPathComponent(rootPath, isDirectory: false).standardizedFileURL.deletingLastPathComponent()
            let primaryCandidate = rootDir.appendingPathComponent(trimmedConfig, isDirectory: false).standardizedFileURL
            let fallbackCandidate = base.appendingPathComponent(trimmedConfig, isDirectory: false).standardizedFileURL
            guard inside(primaryCandidate, folder: base) || inside(fallbackCandidate, folder: base) else {
                throw LedgerFileError("The import_config path (\(trimmedConfig)) must stay inside the selected ledger folder.")
            }
            let configSource: URL
            if inside(primaryCandidate, folder: base), FileManager.default.fileExists(atPath: primaryCandidate.path) {
                configSource = primaryCandidate
            } else if inside(fallbackCandidate, folder: base), FileManager.default.fileExists(atPath: fallbackCandidate.path) {
                configSource = fallbackCandidate
            } else if inside(primaryCandidate, folder: base) {
                configSource = primaryCandidate
            } else {
                throw LedgerFileError("The import_config path (\(trimmedConfig)) must stay inside the selected ledger folder.")
            }

            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("lupine-import-stage-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

            do {
                let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
                let configRel = String(configSource.path.dropFirst(prefix.count))
                let stagedConfig = tempRoot.appendingPathComponent(configRel, isDirectory: false)
                let configDir = configSource.deletingLastPathComponent()

                let skippedDirs: Set<String> = ["__pycache__", ".git", ".venv", "venv", ".pytest_cache", "tests", "node_modules", ".mypy_cache", ".ruff_cache"]
                let allowedExtensions: Set<String> = ["py", "json", "csv", "tsv", "txt", "toml", "yaml", "yml", "ini", "cfg", "beancount"]

                func copyCoordinated(from sourceURL: URL) throws {
                    let standardized = sourceURL.standardizedFileURL
                    guard inside(standardized, folder: base), standardized.path.hasPrefix(prefix) else { return }
                    let rel = String(standardized.path.dropFirst(prefix.count))
                    let destination = tempRoot.appendingPathComponent(rel, isDirectory: false)
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let bytes = try read(standardized)
                    try bytes.write(to: destination, options: .atomic)
                }

                func walkDirectory(_ dir: URL, depth: Int) throws {
                    guard depth <= 6, inside(dir, folder: base) else { return }
                    let entries = try coordinatedDirectoryContents(at: dir)
                    var visitedNames: Set<String> = []
                    for rawEntry in entries {
                        let rawName = rawEntry.lastPathComponent
                        if let materialized = demangleICloudPlaceholder(rawName) {
                            guard visitedNames.insert(materialized).inserted else { continue }
                            let ext = (materialized as NSString).pathExtension.lowercased()
                            if allowedExtensions.contains(ext) {
                                try copyCoordinated(from: dir.appendingPathComponent(materialized, isDirectory: false))
                            }
                            continue
                        }
                        if rawName.hasPrefix(".") { continue }
                        guard visitedNames.insert(rawName).inserted else { continue }
                        let values = try? rawEntry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        if values?.isSymbolicLink == true { continue }
                        if values?.isDirectory == true {
                            if skippedDirs.contains(rawName) { continue }
                            try walkDirectory(rawEntry, depth: depth + 1)
                        } else {
                            let ext = rawEntry.pathExtension.lowercased()
                            if allowedExtensions.contains(ext) {
                                try copyCoordinated(from: rawEntry)
                            }
                        }
                    }
                }

                // Always materialize the configured entry script itself first (handles evicted iCloud placeholder).
                try copyCoordinated(from: configSource)

                let configResolved = configDir.standardizedFileURL.resolvingSymlinksInPath().path
                let baseResolved = base.resolvingSymlinksInPath().path
                let rootDirResolved = rootDir.resolvingSymlinksInPath().path
                if configResolved != baseResolved && configResolved != rootDirResolved {
                    try walkDirectory(configDir, depth: 0)
                } else {
                    // Config sits at ledger root: stage sibling .py/.json files and an optional `importers/` tree.
                    let topEntries = try coordinatedDirectoryContents(at: configDir)
                    for item in topEntries {
                        let name = demangleICloudPlaceholder(item.lastPathComponent) ?? item.lastPathComponent
                        if name.hasPrefix(".") || skippedDirs.contains(name) { continue }
                        let target = configDir.appendingPathComponent(name)
                        let isDir = (try? target.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                        if isDir && (name == "importers" || name == "import") {
                            try walkDirectory(target, depth: 0)
                        } else if !isDir, ["py", "json"].contains((name as NSString).pathExtension.lowercased()) {
                            try copyCoordinated(from: target)
                        }
                    }
                }

                guard FileManager.default.fileExists(atPath: stagedConfig.path) else {
                    throw LedgerFileError("Could not find \(trimmedConfig) in the ledger folder.")
                }
                return StagedImportWorkspace(rootURL: tempRoot, configURL: stagedConfig)
            } catch {
                try? FileManager.default.removeItem(at: tempRoot)
                throw error
            }
        }
    }

    static func listImportDirFiles(folder: URL, importDirs: [String], rootPath: String = defaultRootName) throws -> [ImportDirItem] {
        withAccess(to: folder) {
            let base = folder.standardizedFileURL
            let rootDir = base.appendingPathComponent(rootPath, isDirectory: false).standardizedFileURL.deletingLastPathComponent()
            let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
            var items: [ImportDirItem] = []
            var seen: Set<String> = []

            for dirSpec in importDirs {
                let primaryURL = rootDir.appendingPathComponent(dirSpec, isDirectory: true).standardizedFileURL
                let fallbackURL = base.appendingPathComponent(dirSpec, isDirectory: true).standardizedFileURL
                let dirURL: URL
                let entries: [URL]
                if inside(primaryURL, folder: base), let found = try? coordinatedDirectoryContents(at: primaryURL) {
                    dirURL = primaryURL
                    entries = found
                } else if inside(fallbackURL, folder: base), let found = try? coordinatedDirectoryContents(at: fallbackURL) {
                    dirURL = fallbackURL
                    entries = found
                } else {
                    continue
                }
                for entry in entries {
                    let rawName = entry.lastPathComponent
                    let displayName: String
                    let isPlaceholder: Bool
                    if let real = demangleICloudPlaceholder(rawName) {
                        displayName = real
                        isPlaceholder = true
                    } else if rawName.hasPrefix(".") {
                        continue
                    } else {
                        displayName = rawName
                        isPlaceholder = false
                    }
                    if !isPlaceholder {
                        let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                        if isDir { continue }
                    }
                    let target = dirURL.appendingPathComponent(displayName, isDirectory: false).standardizedFileURL
                    guard target.path.hasPrefix(prefix) else { continue }
                    let rel = String(target.path.dropFirst(prefix.count))
                    if seen.insert(rel).inserted {
                        items.append(ImportDirItem(relativePath: rel, name: displayName, directory: dirSpec))
                    }
                }
            }
            return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    static func copyCoordinatedImportFile(relativePath: String, in folder: URL) throws -> URL {
        try withAccess(to: folder) {
            let base = folder.standardizedFileURL
            let source = base.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
            guard inside(source, folder: base) else {
                throw LedgerFileError("The selected import file is outside the ledger folder.")
            }
            let bytes = try read(source)
            let stagingDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("lupine-import-file-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let destination = stagingDir.appendingPathComponent(source.lastPathComponent, isDirectory: false)
            try bytes.write(to: destination, options: .atomic)
            return destination
        }
    }

    private static func demangleICloudPlaceholder(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 else { return nil }
        let start = name.index(after: name.startIndex)
        let end = name.index(name.endIndex, offsetBy: -7)
        let inner = String(name[start..<end])
        return inner.isEmpty ? nil : inner
    }

    private static func coordinatedDirectoryContents(at dir: URL) throws -> [URL] {
        var coordinationError: NSError?
        var result: Result<[URL], Error>?
        NSFileCoordinator().coordinate(readingItemAt: dir, options: [], error: &coordinationError) { coordinated in
            result = Result {
                try FileManager.default.contentsOfDirectory(
                    at: coordinated,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: []
                )
            }
        }
        if let coordinationError { throw LedgerAccessError(coordinationError) }
        guard let result else { throw LedgerAccessError(LedgerFileError("The directory is unavailable.")) }
        do { return try result.get() }
        catch { throw LedgerAccessError(error) }
    }

    private static func inside(_ file: URL, folder: URL) -> Bool {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let path = file.standardizedFileURL.resolvingSymlinksInPath().path
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func withAccess<T>(to folder: URL, _ work: () throws -> T) rethrows -> T {
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        return try work()
    }

    /// Zero-AST byte scan for top-level `include "..."` lines, skipping `;` comments and `"""` blocks.
    private static func scanIncludePatterns(_ data: Data) -> [String] {
        let includeWord: [UInt8] = Array("include".utf8)
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return [] }
            let count = bytes.count
            var i = 0
            if count >= 3, base[0] == 0xEF, base[1] == 0xBB, base[2] == 0xBF {
                i = 3
            }
            var patterns: [String] = []
            var inTripleQuote = false

            while i < count {
                let lineStart = i
                var lineEnd = i
                while lineEnd < count && base[lineEnd] != 10 {
                    lineEnd += 1
                }
                let effectiveEnd = (lineEnd > lineStart && base[lineEnd - 1] == 13) ? lineEnd - 1 : lineEnd

                if inTripleQuote {
                    var j = lineStart
                    while j + 2 < effectiveEnd {
                        if base[j] == 0x5C { j += 2; continue }
                        if base[j] == 0x22 && base[j + 1] == 0x22 && base[j + 2] == 0x22 {
                            inTripleQuote = false
                            break
                        }
                        j += 1
                    }
                } else {
                    var j = lineStart
                    while j < effectiveEnd && (base[j] == 0x20 || base[j] == 0x09) { j += 1 }
                    if j + includeWord.count < effectiveEnd,
                       base[j] == includeWord[0] {
                        var matches = true
                        for k in 1..<includeWord.count where base[j + k] != includeWord[k] {
                            matches = false
                            break
                        }
                        let after = j + includeWord.count
                        if matches && (base[after] == 0x20 || base[after] == 0x09) {
                            var p = after
                            while p < effectiveEnd && (base[p] == 0x20 || base[p] == 0x09) { p += 1 }
                            if p < effectiveEnd && base[p] == 0x22 {
                                p += 1
                                var decoded: [UInt8] = []
                                var closed = false
                                while p < effectiveEnd {
                                    let b = base[p]
                                    if b == 0x5C, p + 1 < effectiveEnd {
                                        decoded.append(base[p + 1])
                                        p += 2
                                    } else if b == 0x22 {
                                        closed = true
                                        break
                                    } else {
                                        decoded.append(b)
                                        p += 1
                                    }
                                }
                                if closed, let str = String(bytes: decoded, encoding: .utf8), !str.isEmpty {
                                    patterns.append(str)
                                }
                            }
                        }
                    }
                    // Track multiline triple-quoted strings outside comments.
                    var s = j
                    while s < effectiveEnd {
                        let b = base[s]
                        if b == 0x3B { break } // ; comment
                        if b == 0x5C { s += 2; continue }
                        if s + 2 < effectiveEnd && b == 0x22 && base[s + 1] == 0x22 && base[s + 2] == 0x22 {
                            inTripleQuote.toggle()
                            s += 3
                            continue
                        }
                        s += 1
                    }
                }
                i = lineEnd + 1
            }
            return patterns
        }
    }

    /// Strict RFC 3629 UTF-8 validation without allocating a full-file String copy.
    private static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return true }
            let count = bytes.count
            var i = 0
            while i < count {
                while i + 8 <= count {
                    var word: UInt64 = 0
                    memcpy(&word, base + i, 8)
                    if (word & 0x8080_8080_8080_8080) != 0 { break }
                    i += 8
                }
                if i >= count { break }
                let b0 = base[i]
                if b0 < 0x80 {
                    i += 1
                } else if b0 >= 0xC2 && b0 <= 0xDF {
                    guard i + 1 < count, (base[i + 1] & 0xC0) == 0x80 else { return false }
                    i += 2
                } else if b0 == 0xE0 {
                    guard i + 2 < count, base[i + 1] >= 0xA0 && base[i + 1] <= 0xBF,
                          (base[i + 2] & 0xC0) == 0x80 else { return false }
                    i += 3
                } else if (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF) {
                    guard i + 2 < count, (base[i + 1] & 0xC0) == 0x80,
                          (base[i + 2] & 0xC0) == 0x80 else { return false }
                    i += 3
                } else if b0 == 0xED {
                    guard i + 2 < count, base[i + 1] >= 0x80 && base[i + 1] <= 0x9F,
                          (base[i + 2] & 0xC0) == 0x80 else { return false }
                    i += 3
                } else if b0 == 0xF0 {
                    guard i + 3 < count, base[i + 1] >= 0x90 && base[i + 1] <= 0xBF,
                          (base[i + 2] & 0xC0) == 0x80, (base[i + 3] & 0xC0) == 0x80 else { return false }
                    i += 4
                } else if b0 >= 0xF1 && b0 <= 0xF3 {
                    guard i + 3 < count, (base[i + 1] & 0xC0) == 0x80,
                          (base[i + 2] & 0xC0) == 0x80, (base[i + 3] & 0xC0) == 0x80 else { return false }
                    i += 4
                } else if b0 == 0xF4 {
                    guard i + 3 < count, base[i + 1] >= 0x80 && base[i + 1] <= 0x8F,
                          (base[i + 2] & 0xC0) == 0x80, (base[i + 3] & 0xC0) == 0x80 else { return false }
                    i += 4
                } else {
                    return false
                }
            }
            return true
        }
    }

    private static func readBatchWithHashes(_ urls: [URL]) -> [Result<(data: Data, hash: Data), Error>] {
        guard !urls.isEmpty else { return [] }
        if urls.count == 1 {
            return [Result {
                let data = try read(urls[0])
                return (data, Data(SHA256.hash(data: data)))
            }]
        }
        let count = urls.count
        let outPtr = UnsafeMutablePointer<Result<(data: Data, hash: Data), Error>?>.allocate(capacity: count)
        outPtr.initialize(repeating: nil, count: count)
        defer {
            outPtr.deinitialize(count: count)
            outPtr.deallocate()
        }
        let outBox = SendableMutBuffer(base: outPtr)
        let intents = urls.map { NSFileAccessIntent.readingIntent(with: $0, options: []) }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let semaphore = DispatchSemaphore(value: 0)
        let errorPtr = UnsafeMutablePointer<Error?>.allocate(capacity: 1)
        errorPtr.initialize(to: nil)
        defer {
            errorPtr.deinitialize(count: 1)
            errorPtr.deallocate()
        }
        let errorBox = SendableMutBuffer(base: errorPtr)
        NSFileCoordinator().coordinate(with: intents, queue: queue) { coordinationError in
            if let coordinationError {
                errorBox.base[0] = coordinationError
            } else {
                DispatchQueue.concurrentPerform(iterations: count) { i in
                    let coordinated = intents[i].url
                    do {
                        let data = try Data(contentsOf: coordinated)
                        let hash = Data(SHA256.hash(data: data))
                        outBox.base[i] = .success((data, hash))
                    } catch {
                        outBox.base[i] = .failure(LedgerAccessError(error))
                    }
                }
            }
            semaphore.signal()
        }
        semaphore.wait()
        if errorPtr[0] != nil {
            // If batch coordination itself failed (e.g. an evicted/missing item among valid siblings),
            // retry individually so surviving files succeed and only the failing file errors.
            return urls.map { url in
                Result {
                    let data = try read(url)
                    return (data, Data(SHA256.hash(data: data)))
                }
            }
        }
        return (0 ..< count).map { outPtr[$0] ?? .failure(LedgerAccessError(LedgerFileError("The file is unavailable."))) }
    }

    private static func read(_ url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinated in
            result = Result { try Data(contentsOf: coordinated) }
        }
        if let coordinationError { throw LedgerAccessError(coordinationError) }
        guard let result else { throw LedgerAccessError(LedgerFileError("The file is unavailable.")) }
        do { return try result.get() }
        catch { throw LedgerAccessError(error) }
    }

    private static func coordinateWrite(_ url: URL, _ write: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinated in
            result = Result { try write(coordinated) }
        }
        if let coordinationError { throw LedgerAccessError(coordinationError) }
        guard let result else { throw LedgerAccessError(LedgerFileError("The file is not writable.")) }
        try result.get()
    }
}
