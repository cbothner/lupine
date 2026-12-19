import Foundation
import Observation
import OSLog

@MainActor @Observable
final class LedgerStore {
    enum State: Equatable {
        case starting, empty, opening, failed(String), ready, stale(String)
    }

    private(set) var document: LedgerDocument?
    private(set) var revision = 0
    private(set) var sourceID = 0
    private(set) var state: State = .starting
    private(set) var isBusy = false
    private(set) var folder: URL?
    var errorMessage: String?
    var isSample: Bool { document != nil && selected == nil }
    var canWrite: Bool { state == .ready && document != nil && !isBusy }

    // Injected operations also let tests suspend a read without timing assumptions or real bookmarks.
    struct Operations: Sendable {
        var resolve: @Sendable (Data) throws -> (folder: URL, stale: Bool) = { try LedgerFiles.resolve($0) }
        var bookmark: @Sendable (URL) throws -> Data = { try LedgerFiles.bookmark(for: $0) }
        var load: @Sendable (URL, LedgerFiles.Snapshot?) throws -> LedgerFiles.Snapshot = {
            try LedgerFiles.loadComplete(folder: $0, previous: $1)
        }
        fileprivate var usesDefaultSave = true
        var save: @Sendable (LedgerFiles.Change, URL, LedgerDocument) throws -> LedgerFiles.Snapshot = {
            try LedgerFiles.saveComplete($0, in: $1, document: $2)
        } {
            didSet { usesDefaultSave = false }
        }
        var sample: @Sendable () -> Data = { SampleLedger.text(today: LedgerDates.calendar.startOfDay(for: .now)) }

        func performSave(_ change: LedgerFiles.Change, in folder: URL, document: LedgerDocument,
                         previous: LedgerFiles.Snapshot?) throws -> LedgerFiles.Snapshot {
            if usesDefaultSave {
                return try LedgerFiles.saveComplete(change, in: folder, document: document, previous: previous)
            }
            return try save(change, folder, document)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let operations: Operations
    @ObservationIgnored private var sample: Data?
    @ObservationIgnored private var snapshot: LedgerFiles.Snapshot?
    @ObservationIgnored private var selected: URL?
    @ObservationIgnored private var rememberSelection = false
    @ObservationIgnored private var started = false
    private static let bookmarkKey = "lupine.folder-bookmark"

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
        if let selected { await connect(selected, remember: rememberSelection) }
        else { await restoreBookmark() }
    }

    private func restoreBookmark() async {
        guard let bookmark = defaults.data(forKey: Self.bookmarkKey) else {
            state = .empty
            return
        }
        isBusy = true
        state = .opening
        errorMessage = nil
        defer { isBusy = false }
        do {
            let resolve = operations.resolve
            let saved = try await Task.detached(priority: .userInitiated) { try resolve(bookmark) }.value
            await open(saved.folder, remember: saved.stale)
        } catch {
            fail(error)
        }
    }

    func connect(_ selected: URL, remember: Bool = true) async {
        guard !isBusy else { return }
        started = true
        isBusy = true
        defer { isBusy = false }
        await open(selected, remember: remember)
    }

    // Every operation owns the busy guard until its detached work completes. Cancellation of a
    // SwiftUI caller does not cancel the underlying read/write or strand the store in .opening.
    private func open(_ url: URL, remember: Bool) async {
        if selected?.standardizedFileURL != url.standardizedFileURL {
            clearSource()
        }
        // Foundation's security scope belongs to the original URL, not its normalized copy.
        // A new picker grant for the same folder must replace the old grant too.
        selected = url
        if folder != nil { folder = url }
        rememberSelection = rememberSelection || remember
        let shouldRemember = rememberSelection
        state = .opening
        errorMessage = nil
        let previous = snapshot
        let operations = operations
        do {
            let (loaded, bookmark) = try await Task.detached(priority: .userInitiated) {
                let loaded = try operations.load(url, previous)
                return (loaded, shouldRemember ? try? operations.bookmark(url) : nil)
            }.value
            if snapshot?.fingerprint != loaded.fingerprint { publish(loaded.document) }
            snapshot = loaded
            folder = url
            state = .ready
            if shouldRemember {
                if let bookmark {
                    defaults.set(bookmark, forKey: Self.bookmarkKey)
                    rememberSelection = false
                } else { errorMessage = "The ledger is open, but folder access could not be remembered." }
            }
        } catch {
            fail(error)
        }
    }

    func refresh() async {
        guard let folder, !isBusy else { return }
        await connect(folder, remember: false)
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
        guard !isBusy else { return }
        started = true
        defaults.removeObject(forKey: Self.bookmarkKey)
        clearSource()
        errorMessage = nil
        state = .empty
    }

    private func clearSource() {
        sourceID += 1
        if document != nil { document = nil; revision += 1 }
        folder = nil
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
            if let folder {
                let effectiveChange: LedgerFiles.Change
                if case .editBudget(let edit, nil) = change {
                    effectiveChange = .editBudget(edit, expectedHash: snapshot?.fingerprint[edit.path])
                } else {
                    effectiveChange = change
                }
                let operations = operations
                let previous = snapshot
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try operations.performSave(effectiveChange, in: folder, document: before, previous: previous)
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
              let folder, let before = document else {
            LedgerPriceUpdater.logger.warning("Skipped silent price write: store not ready or source changed")
            return false
        }
        let beforeSnapshot = snapshot
        let beforeFingerprint = beforeSnapshot?.fingerprint
        let operations = operations
        do {
            LedgerPriceUpdater.logger.notice("Appending \(lines.count) price lines to \(path, privacy: .public)")
            let loaded = try await Task.detached(priority: .utility) {
                try operations.performSave(.appendPrices(path: path, lines: lines), in: folder, document: before, previous: beforeSnapshot)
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
