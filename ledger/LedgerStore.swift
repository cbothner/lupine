import Foundation
import Observation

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
        var save: @Sendable (LedgerFiles.Change, URL, LedgerDocument) throws -> LedgerFiles.Snapshot = {
            try LedgerFiles.saveComplete($0, in: $1, document: $2)
        }
        var sample: @Sendable () -> Data = { SampleLedger.text(today: LedgerDates.calendar.startOfDay(for: .now)) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let operations: Operations
    @ObservationIgnored private var sample: Data?
    @ObservationIgnored private var snapshot: LedgerFiles.Snapshot?
    @ObservationIgnored private var selected: URL?
    @ObservationIgnored private var rememberSelection = false
    @ObservationIgnored private var started = false
    private static let bookmarkKey = "ledger.folder-bookmark"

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
                let save = operations.save
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try save(effectiveChange, folder, before)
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
        case .editBudget:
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
