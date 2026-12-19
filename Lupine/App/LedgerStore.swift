import Foundation
import Observation
import OSLog

@MainActor @Observable
final class LedgerStore {
    enum State: Equatable {
        case starting, empty, opening, needsFolderAccess(LedgerFolderRequest), failed(String), ready, stale(String)

        var diagnosticTag: String {
            switch self {
            case .starting: "starting"
            case .empty: "empty"
            case .opening: "opening"
            case .needsFolderAccess: "needsFolder"
            case .failed: "failed"
            case .ready: "ready"
            case .stale: "stale"
            }
        }
    }

    private(set) var document: LedgerDocument?
    private(set) var revision = 0
    private(set) var sourceID = 0
    private(set) var state: State = .starting
    private(set) var isBusy = false
    private(set) var location: LedgerFiles.Location?
    private(set) var storageKey: String?
    private(set) var pendingFile: URL?
    private(set) var pendingFolderRequest: LedgerFolderRequest?
    var folder: URL? { location?.folder }
    var rootFile: URL? { location?.rootFileURL }
    var rootPath: String? { location?.rootPath }
    var hasSource: Bool { location != nil }
    var pendingFolderHint: URL? { pendingFolderRequest?.folder ?? (pendingFile ?? rootFile)?.deletingLastPathComponent() }
    var errorMessage: String?
    var isSample: Bool { document != nil && selected == nil }
    var canWrite: Bool { state == .ready && document != nil && !isBusy }

    // Injected operations also let tests suspend a read without timing assumptions or real bookmarks.
    struct Operations: Sendable {
        var resolve: @Sendable (Data) throws -> (url: URL, stale: Bool) = { try LedgerFiles.resolve($0) }
        var bookmark: @Sendable (URL) throws -> Data = { try LedgerFiles.bookmark(for: $0) }
        var load: @Sendable (LedgerFiles.Location, LedgerFiles.Snapshot?) throws -> LedgerFiles.Snapshot = {
            try LedgerFiles.loadComplete(at: $0, previous: $1)
        }
        fileprivate var usesDefaultSave = true
        var save: @Sendable (LedgerFiles.Change, LedgerFiles.Location, LedgerDocument) throws -> LedgerFiles.Snapshot = {
            try LedgerFiles.saveComplete($0, at: $1, document: $2)
        } {
            didSet { usesDefaultSave = false }
        }
        var sample: @Sendable () -> Data = { SampleLedger.text(today: LedgerDates.calendar.startOfDay(for: .now)) }

        func performSave(_ change: LedgerFiles.Change, at location: LedgerFiles.Location, document: LedgerDocument,
                         previous: LedgerFiles.Snapshot?) throws -> LedgerFiles.Snapshot {
            if usesDefaultSave {
                return try LedgerFiles.saveComplete(change, at: location, document: document, previous: previous)
            }
            return try save(change, location, document)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let operations: Operations
    @ObservationIgnored private var sample: Data?
    @ObservationIgnored private var snapshot: LedgerFiles.Snapshot?
    @ObservationIgnored private var selected: LedgerFiles.Location?
    @ObservationIgnored private var rememberSelection = false
    @ObservationIgnored private var started = false
    @ObservationIgnored var onDiagnosticEvent: ((String) -> Void)?
    private static let folderBookmarkKey = "lupine.folder-bookmark"
    private static let fileBookmarkKey = "lupine.file-bookmark"
    private static let rootPathKey = "lupine.root-path"

    init() {
        defaults = .standard
        operations = Operations()
    }

    init(defaults: UserDefaults, operations: Operations = Operations()) {
        self.defaults = defaults
        self.operations = operations
    }

    func restore() async {
        guard !started, !isBusy else { return }
        started = true
        await restoreBookmark()
    }

    func retry() async {
        guard !isBusy else { return }
        if let selected { await connectLocation(selected, remember: rememberSelection) }
        else { await restoreBookmark() }
    }

    private func restoreBookmark() async {
        let folderBookmark = defaults.data(forKey: Self.folderBookmarkKey)
        let fileBookmark = folderBookmark == nil ? defaults.data(forKey: Self.fileBookmarkKey) : nil
        guard let bookmark = folderBookmark ?? fileBookmark else {
            state = .empty
            return
        }
        let isFolder = folderBookmark != nil
        let savedRootPath = defaults.string(forKey: Self.rootPathKey) ?? LedgerFiles.defaultRootName
        isBusy = true
        state = .opening
        errorMessage = nil
        defer { isBusy = false }
        do {
            let resolve = operations.resolve
            let saved = try await Task.detached(priority: .userInitiated) { try resolve(bookmark) }.value
            let target: LedgerFiles.Location = isFolder ? .folder(saved.url, rootPath: savedRootPath) : .file(saved.url)
            await open(target, remember: saved.stale)
        } catch {
            fail(error)
        }
    }

    func connect(_ selected: URL, rootPath: String = LedgerFiles.defaultRootName, remember: Bool = true) async {
        await connectLocation(.folder(selected, rootPath: rootPath), remember: remember)
    }

    func connectFile(_ file: URL, remember: Bool = true) async {
        onDiagnosticEvent?("Store.connectFile busy=\(isBusy) hasFolder=\(location?.hasFolderAccess ?? false) src=\(sourceID)")
        guard !isBusy else { return }
        if case .folder(let currentFolder, _) = location,
           let rel = LedgerFiles.relativePath(of: file, inside: currentFolder) {
            await connectLocation(.folder(currentFolder, rootPath: rel), remember: remember)
            return
        }
        await connectLocation(.file(file), remember: remember)
    }

    func grantFolder(_ folder: URL, remember: Bool = true) async {
        onDiagnosticEvent?("Store.grantFolder busy=\(isBusy) hasPending=\(pendingFile != nil) src=\(sourceID)")
        guard !isBusy else { return }
        guard let targetFile = pendingFile ?? rootFile else {
            await connect(folder, remember: remember)
            return
        }
        guard let rel = LedgerFiles.relativePath(of: targetFile, inside: folder) else {
            let previous = pendingFolderRequest
            let targetFolder = previous?.folder ?? targetFile.deletingLastPathComponent()
            let request = LedgerFolderRequest(
                file: targetFile,
                folder: targetFolder,
                includes: previous?.includes ?? [],
                includeCount: previous?.includeCount ?? 0,
                issue: "You selected “\(folder.lastPathComponent)”, which doesn’t contain “\(targetFile.lastPathComponent)”."
            )
            pendingFile = targetFile
            pendingFolderRequest = request
            errorMessage = nil
            state = .needsFolderAccess(request)
            return
        }
        await connectLocation(.folder(folder, rootPath: rel), remember: remember, pendingGrantFor: targetFile)
    }

    private func connectLocation(_ target: LedgerFiles.Location, remember: Bool, pendingGrantFor: URL? = nil) async {
        guard !isBusy else { return }
        started = true
        isBusy = true
        defer { isBusy = false }
        await open(target, remember: remember, pendingGrantFor: pendingGrantFor)
    }

    // Every operation owns the busy guard until its detached work completes. Cancellation of a
    // SwiftUI caller does not cancel the underlying read/write or strand the store in .opening.
    private func open(_ target: LedgerFiles.Location, remember: Bool, pendingGrantFor: URL? = nil) async {
        let sameKey = selected?.storageKey == target.storageKey
        let kind = target.hasFolderAccess ? "folder" : "file"
        if !sameKey {
            clearSource()
        }
        // Foundation's security scope belongs to the original URL, not its normalized copy.
        // A new picker grant for the same folder or file must replace the old grant too.
        selected = target
        if location != nil {
            location = target
            storageKey = target.storageKey
        }
        rememberSelection = rememberSelection || remember
        let shouldRemember = rememberSelection
        state = .opening
        errorMessage = nil
        let previous = snapshot
        let operations = operations
        let openStart = ProcessInfo.processInfo.systemUptime
        onDiagnosticEvent?("Store.open start kind=\(kind) sameKey=\(sameKey) hadPrev=\(previous != nil) src=\(sourceID) rev=\(revision)")
        do {
            let (loaded, bookmark) = try await Task.detached(priority: .userInitiated) {
                let loaded = try operations.load(target, previous)
                return (loaded, shouldRemember ? try? operations.bookmark(target.accessURL) : nil)
            }.value
            let durMs = Int((ProcessInfo.processInfo.systemUptime - openStart) * 1000)
            let docWasNil = document == nil
            let fpChanged = snapshot?.fingerprint != loaded.fingerprint
            if docWasNil || fpChanged { publish(loaded.document) }
            snapshot = loaded
            location = target
            storageKey = target.storageKey
            pendingFile = nil
            pendingFolderRequest = nil
            state = .ready
            onDiagnosticEvent?("Store.open ready kind=\(kind) durMs=\(durMs) docWasNil=\(docWasNil) fpChanged=\(fpChanged) env=\(loaded.document.budget.hasEnvelopeDirectives) src=\(sourceID) rev=\(revision)")
            if shouldRemember {
                if let bookmark {
                    switch target {
                    case .folder(_, let rootPath):
                        defaults.set(bookmark, forKey: Self.folderBookmarkKey)
                        defaults.set(rootPath, forKey: Self.rootPathKey)
                        defaults.removeObject(forKey: Self.fileBookmarkKey)
                    case .file:
                        defaults.set(bookmark, forKey: Self.fileBookmarkKey)
                        defaults.removeObject(forKey: Self.folderBookmarkKey)
                        defaults.removeObject(forKey: Self.rootPathKey)
                    }
                    rememberSelection = false
                } else {
                    errorMessage = target.hasFolderAccess
                        ? "The ledger is open, but folder access could not be remembered."
                        : "The ledger is open, but file access could not be remembered."
                }
            }
        } catch let needsFolder as LedgerNeedsFolderAccessError {
            let durMs = Int((ProcessInfo.processInfo.systemUptime - openStart) * 1000)
            pendingFile = needsFolder.file
            pendingFolderRequest = needsFolder.request
            state = .needsFolderAccess(needsFolder.request)
            onDiagnosticEvent?("Store.open needsFolder durMs=\(durMs) src=\(sourceID) rev=\(revision)")
        } catch let access as LedgerAccessError where access.isOutsideFolder && pendingGrantFor != nil {
            let durMs = Int((ProcessInfo.processInfo.systemUptime - openStart) * 1000)
            let file = pendingGrantFor!
            let previous = pendingFolderRequest
            let targetFolder: URL
            if let pattern = access.outsidePattern, let dir = access.outsideBaseDirectory {
                targetFolder = LedgerFiles.requiredFolder(covering: target.baseURL, file: file, pattern: pattern, baseDirectory: dir)
            } else {
                targetFolder = previous?.folder ?? file.deletingLastPathComponent()
            }
            let detail: String
            if let pattern = access.outsidePattern {
                detail = "“\(target.baseURL.lastPathComponent)” doesn’t include “\(pattern)”."
            } else {
                detail = "“\(target.baseURL.lastPathComponent)” doesn’t cover all included files."
            }
            let request = LedgerFolderRequest(
                file: file,
                folder: targetFolder,
                includes: previous?.includes ?? [],
                includeCount: previous?.includeCount ?? 0,
                issue: detail
            )
            pendingFile = file
            pendingFolderRequest = request
            state = .needsFolderAccess(request)
            onDiagnosticEvent?("Store.open outsideFolder durMs=\(durMs) src=\(sourceID) rev=\(revision)")
        } catch {
            let durMs = Int((ProcessInfo.processInfo.systemUptime - openStart) * 1000)
            fail(error)
            onDiagnosticEvent?("Store.open error durMs=\(durMs) state=\(state.diagnosticTag) src=\(sourceID) rev=\(revision)")
        }
    }

    func refresh() async {
        guard let location, !isBusy else { return }
        await connectLocation(location, remember: false)
    }

    func exploreSample() async {
        guard !isBusy else { return }
        started = true
        isBusy = true
        defer { isBusy = false }
        clearSource()
        state = .opening
        errorMessage = nil
        let makeSample = operations.sample
        let (bytes, loaded) = await Task.detached(priority: .userInitiated) {
            let bytes = makeSample()
            return (bytes, SampleLedger.load(bytes))
        }.value
        sample = bytes
        publish(loaded)
        state = .ready
    }

    func disconnect() {
        onDiagnosticEvent?("Store.disconnect busy=\(isBusy) src=\(sourceID) rev=\(revision)")
        guard !isBusy else { return }
        started = true
        defaults.removeObject(forKey: Self.folderBookmarkKey)
        defaults.removeObject(forKey: Self.fileBookmarkKey)
        defaults.removeObject(forKey: Self.rootPathKey)
        clearSource()
        errorMessage = nil
        state = .empty
    }

    private func clearSource() {
        sourceID += 1
        if document != nil { document = nil; revision += 1 }
        location = nil
        storageKey = nil
        pendingFile = nil
        pendingFolderRequest = nil
        selected = nil
        snapshot = nil
        sample = nil
        rememberSelection = false
    }

    private func publish(_ loaded: LedgerDocument) {
        document = loaded
        revision += 1
    }

    private func fail(_ error: Error) {
        let message = error.localizedDescription
        state = document == nil ? .failed(message) : .stale(message)
    }

    func save(_ change: LedgerFiles.Change) async throws {
        guard canWrite, let before = document else {
            throw LedgerFileError(isBusy ? "The ledger is busy. Try again in a moment." : "Reload or open the ledger before saving.")
        }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            if let location {
                let effectiveChange: LedgerFiles.Change
                if case .editBudget(let edit, nil) = change {
                    effectiveChange = .editBudget(edit, expectedHash: snapshot?.fingerprint[edit.path])
                } else {
                    effectiveChange = change
                }
                let operations = operations
                let previous = snapshot
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try operations.performSave(effectiveChange, at: location, document: before, previous: previous)
                }.value
                snapshot = loaded
                publish(loaded.document)
            } else if let sample {
                let (bytes, loaded) = try await Task.detached(priority: .userInitiated) {
                    try Self.saveSample(change, bytes: sample, document: before)
                }.value
                self.sample = bytes
                publish(loaded)
            }
        } catch let needsFolder as LedgerNeedsFolderAccessError {
            pendingFile = needsFolder.file
            pendingFolderRequest = needsFolder.request
            state = .needsFolderAccess(needsFolder.request)
            throw needsFolder
        } catch {
            if error is LedgerAccessError { fail(error) }
            throw error
        }
    }

    /// Appends freshly fetched market prices in the background without interrupting UI state or surfacing errors.
    func applySilentPriceUpdate(path: String, lines: [String], expectedSourceID: Int) async -> Bool {
        guard !lines.isEmpty else { return true }
        for _ in 0..<25 where isBusy && sourceID == expectedSourceID {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return false }
        }
        guard sourceID == expectedSourceID, !isBusy, state == .ready, !isSample,
              let location, let before = document else {
            LedgerPriceUpdater.logger.warning("Skipped silent price write: store not ready or source changed")
            return false
        }
        let beforeSnapshot = snapshot
        let beforeFingerprint = beforeSnapshot?.fingerprint
        let operations = operations
        do {
            LedgerPriceUpdater.logger.notice("Appending \(lines.count) price lines to \(path, privacy: .public)")
            let loaded = try await Task.detached(priority: .utility) {
                try operations.performSave(.appendPrices(path: path, lines: lines), at: location, document: before, previous: beforeSnapshot)
            }.value
            guard sourceID == expectedSourceID else { return false }
            let changed = snapshot?.fingerprint != loaded.fingerprint
            if !isBusy && snapshot?.fingerprint == beforeFingerprint {
                if changed { publish(loaded.document) }
                snapshot = loaded
            } else if !isBusy {
                await refresh()
            }
            LedgerPriceUpdater.logger.notice("Silent price write finished (changed=\(changed), total prices=\(loaded.document.prices.count))")
            return true
        } catch {
            LedgerPriceUpdater.logger.error("Silent price write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    nonisolated private static func saveSample(_ change: LedgerFiles.Change, bytes: Data,
                                               document: LedgerDocument) throws -> (Data, LedgerDocument) {
        // The sample is intentionally transient, including edits.
        if case .editBudget(let edit, _) = change {
            let output = try LedgerBudgetEditor.apply(edit, to: bytes, format: document.presentation.format)
            let updated = SampleLedger.load(output)
            if updated.notices.count > document.notices.count, let issue = updated.notices.last {
                throw LedgerFileError(issue.message)
            }
            let checkDate = max(LedgerDates.calendar.startOfDay(for: .now), edit.month.firstDay)
            let errors = LedgerBudget.build(document: updated, today: checkDate).errors
            if let first = errors.first { throw LedgerFileError(first) }
            return (output, updated)
        }
        if case .appendPrices(_, let lines) = change {
            var bytes = bytes
            let prefix = bytes.isEmpty || bytes.last == 10 ? "" : "\n"
            bytes.append(contentsOf: (prefix + lines.joined(separator: "\n") + "\n").utf8)
            return (bytes, SampleLedger.load(bytes))
        }
        if case .appendEntries(_, let entries) = change {
            guard !entries.isEmpty else { return (bytes, document) }
            var bytes = bytes
            let startLine = bytes.reduce(2) { $0 + ($1 == 10 ? 1 : 0) }
            let joined = entries.map { $0.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines) }
                .joined(separator: "\n\n")
            let prefix = bytes.isEmpty ? "" : (bytes.last == 10 ? "\n" : "\n\n")
            bytes.append(contentsOf: (prefix + joined + "\n").utf8)
            let updated = SampleLedger.load(bytes)
            if let issue = updated.notices.first(where: { $0.line >= startLine }) {
                throw LedgerFileError(issue.message)
            }
            return (bytes, updated)
        }
        if case .appendBalance(_, let text) = change {
            let clean = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
            let isolated = Beancount.parse(Data(clean.utf8), path: document.root)
            guard !clean.contains("\n"), !clean.contains("\0"),
                  isolated.document.notices.isEmpty, isolated.document.transactions.isEmpty,
                  isolated.checks.count == 1, case .balance = isolated.checks[0].kind else {
                throw LedgerFileError("Enter one valid Beancount balance assertion.")
            }
            var bytes = bytes
            let prefix = bytes.isEmpty ? "" : (bytes.last == 10 ? "\n" : "\n\n")
            let line = bytes.reduce(1) { $0 + ($1 == 10 ? 1 : 0) } + prefix.filter(\.isNewline).count
            bytes.append(contentsOf: (prefix + clean + "\n").utf8)
            let updated = SampleLedger.load(bytes)
            guard updated.balanceAssertions.contains(where: { $0.line == line }) else {
                throw LedgerFileError("Could not add the balance assertion.")
            }
            return (bytes, updated)
        }
        if case .delete(let source) = change {
            let updatedBytes = try LedgerFiles.removingSourceRange(source, from: bytes)
            let updated = SampleLedger.load(updatedBytes)
            if updated.notices.count > document.notices.count, let issue = updated.notices.last {
                throw LedgerFileError(issue.message)
            }
            return (updatedBytes, updated)
        }
        var bytes = bytes
        let entry: String
        let changedLine: Int
        switch change {
        case .append(_, let text):
            entry = text
            changedLine = bytes.reduce(2) { $0 + ($1 == 10 ? 1 : 0) }
            bytes.append(contentsOf: ("\n" + text + "\n").utf8)
        case .replace(let source, let text):
            guard source.bytes.upperBound <= bytes.count, bytes.subdata(in: source.bytes) == source.original else {
                throw LedgerFileError("This transaction changed. Open it again.")
            }
            entry = text.trimmingCharacters(in: .newlines)
            changedLine = source.line
            bytes.replaceSubrange(source.bytes, with: (entry + (source.original.last == 10 ? "\n" : "")).utf8)
        case .delete, .editBudget, .appendPrices, .appendEntries, .appendBalance:
            preconditionFailure("Handled above")
        }
        let isolated = Beancount.parse(Data(entry.utf8), path: document.root)
        guard isolated.document.notices.isEmpty, isolated.document.transactions.count == 1,
              isolated.document.transactions.first.map({ $0.postings.count >= 2 && $0.source?.bytes == 0..<entry.utf8.count }) == true else {
            throw LedgerFileError("Enter one valid Beancount transaction with at least two postings.")
        }
        let updated = SampleLedger.load(bytes)
        if let issue = updated.notices.first(where: { $0.line == changedLine }) { throw LedgerFileError(issue.message) }
        guard updated.transactions.contains(where: { $0.source?.line == changedLine }) else {
            throw LedgerFileError("The transaction could not be booked.")
        }
        return (bytes, updated)
    }
}
