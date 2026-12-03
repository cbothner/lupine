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
    struct Snapshot: Sendable {
        let document: LedgerDocument
        // In-memory only: content digests, not timestamps; no extra copy of private source bytes.
        let fingerprint: [String: Data]
    }

    enum Change: Sendable {
        case append(path: String, text: String)
        case replace(source: LedgerSource, text: String)
        case editBudget(LedgerBudgetEdit, expectedHash: Data? = nil)
        case appendPrices(path: String, lines: [String])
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

    static func saveComplete(_ change: Change, in folder: URL, document: LedgerDocument) throws -> Snapshot {
        try saveSnapshot(change, in: folder, document: document, requireComplete: true)
    }

    private static func saveSnapshot(_ change: Change, in folder: URL, document: LedgerDocument,
                                     requireComplete: Bool) throws -> Snapshot {
        try withAccess(to: folder) {
            if case .editBudget(let edit, let expectedHash) = change {
                return try saveBudget(edit, expectedHash: expectedHash, in: folder, document: document, requireComplete: requireComplete)
            }
            if case .appendPrices(let path, let lines) = change {
                return try savePrices(path: path, lines: lines, in: folder, document: document, requireComplete: requireComplete)
            }
            let path: String
            let text: String
            let original: LedgerSource?
            switch change {
            case .append(let file, let entry): (path, text, original) = (file, entry, nil)
            case .replace(let source, let entry): (path, text, original) = (source.path, entry, source)
            case .editBudget, .appendPrices: preconditionFailure("Handled above")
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
                guard original.bytes.upperBound <= snapshot.count, snapshot.subdata(in: original.bytes) == original.original else {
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
            let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete)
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

    private static func savePrices(path: String, lines: [String], in folder: URL,
                                   document: LedgerDocument, requireComplete: Bool) throws -> Snapshot {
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
            return try loadDocument(in: folder, requireComplete: requireComplete)
        }
        let newline = snapshot.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
        let prefix = snapshot.isEmpty || snapshot.last == 10 ? "" : newline
        var output = snapshot
        output.append(contentsOf: (prefix + toAppend.joined(separator: newline) + newline).utf8)
        let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete)
        try rejectNewNotices(before: document, after: loaded.document)
        try writeVerified(output, matching: snapshot, to: target, inside: folder)
        return loaded
    }

    private static func saveBudget(_ edit: LedgerBudgetEdit, expectedHash: Data?, in folder: URL,
                                   document: LedgerDocument, requireComplete: Bool) throws -> Snapshot {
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
        let loaded = try loadDocument(in: folder, override: (path, output), requireComplete: requireComplete)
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

    private static func loadDocument(in folder: URL, override: (path: String, data: Data)? = nil,
                                     requireComplete: Bool = false, previous: Snapshot? = nil) throws -> Snapshot {
        var document = LedgerDocument()
        var fingerprint: [String: Data] = [:]
        var visited: Set<String> = []
        var checks: [LedgerCheck] = []
        let base = folder.standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"

        func visit(_ file: URL, referringPath: String? = nil, line: Int = 0) throws {
            let file = file.standardizedFileURL
            guard inside(file, folder: folder), file.path.hasPrefix(prefix) else {
                throw LedgerFileError("Includes must be inside the selected folder.")
            }
            let path = String(file.path.dropFirst(prefix.count))
            let identity = file.resolvingSymlinksInPath().path
            guard visited.insert(identity).inserted else { return }
            do {
                let bytes = try (override?.path == path ? override!.data : read(file))
                guard String(data: bytes, encoding: .utf8) != nil else { throw LedgerFileError("File is not UTF-8.") }
                fingerprint[path] = Data(SHA256.hash(data: bytes))
                let parsed = Beancount.parse(bytes, path: path)
                document.files.append(path)
                document.transactions += parsed.document.transactions
                document.prices += parsed.document.prices
                for file in parsed.document.priceFiles where !document.priceFiles.contains(file) {
                    document.priceFiles.append(file)
                }
                document.commodityPrices.merge(parsed.document.commodityPrices) { _, newer in newer }
                document.datedEntries.formUnion(parsed.document.datedEntries)
                document.notices += parsed.document.notices
                checks += parsed.checks
                for (name, account) in parsed.document.accounts {
                    if let previous = document.accounts[name] {
                        document.accounts[name] = LedgerAccount(name: name, opened: previous.opened ?? account.opened,
                            closed: previous.closed ?? account.closed, currencies: previous.currencies.isEmpty ? account.currencies : previous.currencies,
                            booking: previous.booking ?? account.booking)
                    } else { document.accounts[name] = account }
                }
                for currency in parsed.document.operatingCurrencies where !document.operatingCurrencies.contains(currency) {
                    document.operatingCurrencies.append(currency)
                }
                document.roots.merge(parsed.document.roots) { current, _ in current }
                if referringPath == nil { document.booking = parsed.document.booking }
                else {
                    document.booking.implicitPrices = document.booking.implicitPrices || parsed.document.booking.implicitPrices
                    document.booking.autoOpenParents.formUnion(parsed.document.booking.autoOpenParents)
                }
                document.presentation.format.places.merge(parsed.document.presentation.format.places) { original, _ in original }
                document.presentation.collapsePatterns += parsed.document.presentation.collapsePatterns
                document.presentation.collapseMetadata.merge(parsed.document.presentation.collapseMetadata) { original, _ in original }
                document.presentation.format.localeIdentifier = document.presentation.format.localeIdentifier ?? parsed.document.presentation.format.localeIdentifier
                if referringPath == nil { document.presentation.showClosed = parsed.document.presentation.showClosed }
                document.acb.accountRoots.formUnion(parsed.document.acb.accountRoots)
                document.acb.residencyDates.formUnion(parsed.document.acb.residencyDates)
                document.acb.openingValues += parsed.document.acb.openingValues
                document.budget.merge(parsed.document.budget)
                for entry in parsed.includes {
                    do {
                        let matches = try expand(entry.path, from: file.deletingLastPathComponent(), inside: base, requireComplete: requireComplete)
                        guard !matches.isEmpty else { throw LedgerFileError("No file matches \(entry.path).") }
                        for match in matches { try visit(match, referringPath: path, line: entry.line) }
                    } catch {
                        if requireComplete { throw LedgerAccessError(error) }
                        document.notices.append(.init(path: path, line: entry.line, message: error.localizedDescription))
                    }
                }
            } catch {
                if requireComplete { throw LedgerAccessError(error) }
                if let referringPath {
                    document.notices.append(.init(path: referringPath, line: line, message: "Could not read \(path): \(error.localizedDescription)"))
                } else {
                    throw LedgerFileError("Could not open \(path). Select the folder containing \(path) and its includes.\n\n\(error.localizedDescription)")
                }
            }
        }
        do { try visit(base.appendingPathComponent(document.root, isDirectory: false)) }
        catch {
            if requireComplete { throw LedgerAccessError(error) }
            throw error
        }
        // Still read every source and rediscover every include before reusing the booked document.
        if let previous, previous.fingerprint == fingerprint { return previous }
        LedgerBooking.finish(&document, checks: checks)
        return Snapshot(document: document, fingerprint: fingerprint)
    }

    private static func expand(_ pattern: String, from directory: URL, inside folder: URL, requireComplete: Bool) throws -> [URL] {
        let absolute: String
        if pattern.hasPrefix("/") { absolute = pattern }
        else if pattern.hasPrefix("~") { absolute = (pattern as NSString).expandingTildeInPath }
        else { absolute = directory.path + "/" + pattern }
        let prefix = folder.path + (folder.path.hasSuffix("/") ? "" : "/")
        guard absolute.hasPrefix(prefix) else { throw LedgerFileError("Include is outside the selected folder: \(pattern).") }
        let components = absolute.dropFirst(prefix.count).split(separator: "/").map(String.init)
        let fileManager = FileManager.default
        var globVisited: Set<String> = []

        func walk(_ current: URL, at index: Int) throws -> [URL] {
            guard inside(current, folder: folder) else { throw LedgerFileError("Include is outside the selected folder: \(pattern).") }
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
                let children = try fileManager.contentsOfDirectory(at: current, includingPropertiesForKeys: [.isDirectoryKey])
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
