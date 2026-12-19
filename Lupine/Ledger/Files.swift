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
    var errorDescription: String? { message }
    init(_ error: Error) { message = error.localizedDescription }
}

enum LedgerFiles {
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

    static func load(folder: URL) throws -> LedgerDocument {
        try withAccess(to: folder) { try loadDocument(in: folder).document }
    }

    /// The app must not replace a complete ledger with a partial include tree.
    /// Legacy callers keep the notice-producing reader above.
    static func loadComplete(folder: URL, previous: Snapshot? = nil) throws -> Snapshot {
        try withAccess(to: folder) {
            do { return try loadDocument(in: folder, requireComplete: true, previous: previous) }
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

    static func resolve(_ bookmark: Data) throws -> (folder: URL, stale: Bool) {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = .withoutUI
        #endif
        let folder = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        return (folder, stale)
    }

    @discardableResult
    static func save(_ change: Change, in folder: URL, document: LedgerDocument) throws -> LedgerDocument {
        try saveSnapshot(change, in: folder, document: document, requireComplete: false).document
    }

    static func saveComplete(_ change: Change, in folder: URL, document: LedgerDocument, previous: Snapshot? = nil) throws -> Snapshot {
        try saveSnapshot(change, in: folder, document: document, requireComplete: true, previous: previous)
    }

    private static func saveSnapshot(_ change: Change, in folder: URL, document: LedgerDocument,
                                     requireComplete: Bool, previous: Snapshot? = nil) throws -> Snapshot {
        try withAccess(to: folder) {
            if case .editBudget(let edit, let expectedHash) = change {
                return try saveBudget(edit, expectedHash: expectedHash, in: folder, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .appendPrices(let path, let lines) = change {
                return try savePrices(path: path, lines: lines, in: folder, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .appendEntries(let path, let entries) = change {
                return try saveAppendedEntries(path: path, entries: entries, in: folder, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .appendBalance(let path, let text) = change {
                return try saveBalanceAssertion(path: path, text: text, in: folder, document: document, requireComplete: requireComplete, previous: previous)
            }
            if case .delete(let source) = change {
                return try deleteTransaction(source: source, in: folder, document: document, requireComplete: requireComplete, previous: previous)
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
            let target = folder.appendingPathComponent(path, isDirectory: false)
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
            let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete, previous: previous)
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

    private static func deleteTransaction(source: LedgerSource, in folder: URL,
                                          document: LedgerDocument, requireComplete: Bool,
                                          previous: Snapshot? = nil) throws -> Snapshot {
        let path = source.path
        guard document.files.contains(path) else { throw LedgerFileError("This file is no longer in the ledger.") }
        let target = folder.appendingPathComponent(path, isDirectory: false)
        guard inside(target, folder: folder) else { throw LedgerFileError("The file is outside the selected folder.") }
        let snapshot = try read(target)
        let output = try removingSourceRange(source, from: snapshot)
        let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete, previous: previous)
        try rejectNewNotices(before: document, after: loaded.document)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func saveAppendedEntries(path: String, entries: [String], in folder: URL,
                                            document: LedgerDocument, requireComplete: Bool,
                                            previous: Snapshot? = nil) throws -> Snapshot {
        guard !entries.isEmpty else {
            return try loadDocument(in: folder, requireComplete: requireComplete, previous: previous)
        }
        guard document.files.contains(path) else { throw LedgerFileError("This file is no longer in the ledger.") }
        let target = folder.appendingPathComponent(path, isDirectory: false)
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

        let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete, previous: previous)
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

    private static func saveBalanceAssertion(path: String, text: String, in folder: URL,
                                             document: LedgerDocument, requireComplete: Bool,
                                             previous: Snapshot? = nil) throws -> Snapshot {
        guard document.files.contains(path) else { throw LedgerFileError("This file is no longer in the ledger.") }
        let target = folder.appendingPathComponent(path, isDirectory: false)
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

        let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete, previous: previous)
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

    private static func savePrices(path: String, lines: [String], in folder: URL,
                                   document: LedgerDocument, requireComplete: Bool,
                                   previous: Snapshot? = nil) throws -> Snapshot {
        struct PriceKey: Hashable {
            var date: Date
            var currency: String
            var quote: String
        }
        guard document.files.contains(path) else { throw LedgerFileError("This prices file is no longer in the ledger.") }
        let target = folder.appendingPathComponent(path, isDirectory: false)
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
            return try loadDocument(in: folder, requireComplete: requireComplete, previous: previous)
        }
        let newline = snapshot.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
        let prefix = snapshot.isEmpty || snapshot.last == 10 ? "" : newline
        var output = snapshot
        output.append(contentsOf: (prefix + toAppend.joined(separator: newline) + newline).utf8)
        let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete, previous: previous)
        try rejectNewNotices(before: document, after: loaded.document)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func saveBudget(_ edit: LedgerBudgetEdit, expectedHash: Data?, in folder: URL,
                                   document: LedgerDocument, requireComplete: Bool,
                                   previous: Snapshot? = nil) throws -> Snapshot {
        let path = edit.path
        guard document.files.contains(path) else { throw LedgerFileError("This budget file is no longer in the ledger.") }
        let target = folder.appendingPathComponent(path, isDirectory: false)
        guard inside(target, folder: folder) else { throw LedgerFileError("The budget file is outside the selected folder.") }
        let snapshot = try read(target)
        if let expectedHash, Data(SHA256.hash(data: snapshot)) != expectedHash {
            throw LedgerFileError("The budget file changed on disk. Reload the ledger and try again.")
        }
        let output = try LedgerBudgetEditor.apply(edit, to: snapshot, format: document.presentation.format)
        guard String(data: output, encoding: .utf8) != nil, !output.contains(0) else {
            throw LedgerFileError("Could not encode updated budget file.")
        }
        let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete, previous: previous)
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

    private static func loadDocument(in folder: URL, override: (path: String, data: Data)? = nil,
                                     requireComplete: Bool = false, previous: Snapshot? = nil) throws -> Snapshot {
        let boundary = FolderBoundary(folder)
        let base = boundary.base
        let prefix = boundary.prefix
        let rootName = LedgerDocument().root
        let rootURL = base.appendingPathComponent(rootName, isDirectory: false).standardizedFileURL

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
                    prefetchURLs.append(std)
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
                    prefetchURLs.append(std)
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
                    needReadURLs.append(std)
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

        func walkDFS(_ file: URL, referringPath: String? = nil, line: Int = 0) throws {
            let std = file.standardizedFileURL
            let identity = resolveIdentity(std)
            guard boundary.containsResolved(identity), std.path.hasPrefix(prefix) else {
                throw LedgerFileError("Includes must be inside the selected folder.")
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
                    throw LedgerFileError("Could not open \(path). Select the folder containing \(path) and its includes.\n\n\(err.localizedDescription)")
                }
            }
            switch outcome {
            case .failure(_, let error):
                if requireComplete { throw LedgerAccessError(error) }
                if let referringPath {
                    allMatchedPrevious = false
                    events.append(.notice(path: referringPath, line: line, message: "Could not read \(path): \(error.localizedDescription)"))
                } else {
                    throw LedgerFileError("Could not open \(path). Select the folder containing \(path) and its includes.\n\n\(error.localizedDescription)")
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
                        if requireComplete { throw LedgerAccessError(error) }
                        allMatchedPrevious = false
                        events.append(.notice(path: path, line: incLine, message: error.localizedDescription))
                    case .matches(let incLine, let urls):
                        for match in urls {
                            do {
                                try walkDFS(match, referringPath: path, line: incLine)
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
        guard absolute.hasPrefix(prefix) else { throw LedgerFileError("Include is outside the selected folder: \(pattern).") }
        let components = absolute.dropFirst(prefix.count).split(separator: "/").map(String.init)
        let fileManager = FileManager.default
        var globVisited: Set<String> = []

        func walk(_ current: URL, at index: Int) throws -> [URL] {
            guard boundary.contains(current) else { throw LedgerFileError("Include is outside the selected folder: \(pattern).") }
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

    static func stageImportWorkspace(folder: URL, configRelativePath: String) throws -> StagedImportWorkspace {
        try withAccess(to: folder) {
            let base = folder.standardizedFileURL
            let trimmedConfig = configRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedConfig.isEmpty else {
                throw LedgerFileError("No Fava import_config option is configured in your ledger.")
            }
            let configSource = base.appendingPathComponent(trimmedConfig, isDirectory: false).standardizedFileURL
            guard inside(configSource, folder: base) else {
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

                if configDir.standardizedFileURL.resolvingSymlinksInPath().path != base.resolvingSymlinksInPath().path {
                    try walkDirectory(configDir, depth: 0)
                } else {
                    // Config sits at ledger root: stage sibling .py/.json files and an optional `importers/` tree.
                    let topEntries = try coordinatedDirectoryContents(at: base)
                    for item in topEntries {
                        let name = demangleICloudPlaceholder(item.lastPathComponent) ?? item.lastPathComponent
                        if name.hasPrefix(".") || skippedDirs.contains(name) { continue }
                        let target = base.appendingPathComponent(name)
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

    static func listImportDirFiles(folder: URL, importDirs: [String]) throws -> [ImportDirItem] {
        withAccess(to: folder) {
            let base = folder.standardizedFileURL
            let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
            var items: [ImportDirItem] = []
            var seen: Set<String> = []

            for dirSpec in importDirs {
                let dirURL = base.appendingPathComponent(dirSpec, isDirectory: true).standardizedFileURL
                guard inside(dirURL, folder: base) else { continue }
                guard let entries = try? coordinatedDirectoryContents(at: dirURL) else { continue }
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
