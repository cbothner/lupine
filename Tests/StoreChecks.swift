import Foundation

struct StoreChecks {
    static let bookmarkKey = "lupine.folder-bookmark"
    static let transaction = """
        2025-01-02 * "Synthetic purchase"
          Expenses:Test  3 CAD
          Assets:Test  -3 CAD
        """
    static let rootText = """
        2024-01-01 open Assets:Test
        2024-01-01 open Expenses:Test
        include "entries/*.bean"
        """

    @MainActor static func run() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "StoreChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: workspace)
        }
        let folder = workspace.appendingPathComponent("first")
        try fixture(folder)
        try await lifecycle(defaults: defaults, folder: folder)
        try await realFiles(defaults: defaults, folder: folder, workspace: workspace)
        try await delayedWork(defaults: defaults, folder: folder, workspace: workspace)
    }

    static func check(_ value: @autoclosure () -> Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) throws {
        if !value() { throw LedgerFileError("Store check failed (\(file):\(line)): \(message)") }
    }

    static func background() throws {
        try check(!Thread.isMainThread, "source work runs off main thread")
    }

    static func fixture(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("entries"), withIntermediateDirectories: true)
        try Data(rootText.utf8).write(to: folder.appendingPathComponent("ledger.beancount"))
        try Data(transaction.utf8).write(to: folder.appendingPathComponent("entries/one.bean"))
    }

    static func operations(folder: URL) -> LedgerStore.Operations {
        var operations = LedgerStore.Operations()
        operations.resolve = { _ in
            try background()
            return (folder, true)
        }
        operations.bookmark = { _ in
            try background()
            return Data("synthetic bookmark".utf8)
        }
        operations.load = {
            try background()
            return try LedgerFiles.loadComplete(folder: $0, previous: $1)
        }
        operations.save = {
            try background()
            return try LedgerFiles.saveComplete($0, in: $1, document: $2)
        }
        operations.sample = {
            precondition(!Thread.isMainThread, "sample generation must be detached")
            return Data(transaction.utf8)
        }
        return operations
    }

    @MainActor static func fails(_ store: LedgerStore, _ change: LedgerFiles.Change, file: StaticString = #fileID, line: UInt = #line) async throws {
        do { try await store.save(change) }
        catch { return }
        throw LedgerFileError("Expected save failure (\(file):\(line))")
    }

    @MainActor static func lifecycle(defaults: UserDefaults, folder: URL) async throws {
        var ops = operations(folder: folder)
        ops.resolve = { _ in
            try background()
            throw LedgerFileError("Synthetic unavailable bookmark")
        }
        let store = LedgerStore(defaults: defaults, operations: ops)
        try check(store.state == .starting && store.document == nil && !store.isSample && !store.canWrite, "no implicit sample")
        await store.restore()
        try check(store.state == .empty && store.document == nil, "no bookmark starts empty")
        try await fails(store, .append(path: "ledger.beancount", text: transaction))
        defaults.set(Data([0]), forKey: bookmarkKey)
        let failed = LedgerStore(defaults: defaults, operations: ops)
        await failed.restore()
        try check(failed.state == .failed("Synthetic unavailable bookmark") && failed.document == nil && !failed.isBusy && failed.errorMessage == nil, "failed bookmark has no ledger or duplicate modal error")
        await failed.retry()
        try check(failed.state == .failed("Synthetic unavailable bookmark"), "retry resolves bookmark again")
        failed.disconnect()
        try check(failed.state == .empty && defaults.data(forKey: bookmarkKey) == nil, "disconnect forgets bookmark without sample")
        await store.exploreSample()
        try check(store.state == .ready && store.isSample && store.canWrite && store.document?.transactions.count == 1, "explicit sample")
        let id = store.sourceID
        let revision = store.revision
        try await fails(store, .append(path: "ledger.beancount", text: "invalid draft"))
        try check(store.state == .ready && store.canWrite && store.revision == revision, "invalid sample draft is not an access failure")
        try await store.save(.append(path: "ledger.beancount", text: transaction))
        try check(store.document?.transactions.count == 2 && store.sourceID == id && store.revision == revision + 1, "sample save stays in same source")
        store.disconnect()
        try check(store.document == nil && !store.isSample && store.state == .empty, "disconnect clears sample")

        defaults.set(Data([1]), forKey: bookmarkKey)
        let restored = LedgerStore(defaults: defaults, operations: operations(folder: folder))
        await restored.restore()
        try check(restored.state == .ready && restored.folder == folder && !restored.isSample, "restore resolves and loads selected folder")
        try check(defaults.data(forKey: bookmarkKey) == Data("synthetic bookmark".utf8), "stale bookmark renewed off main")
        let restoredRevision = restored.revision
        await restored.restore()
        try check(restored.revision == restoredRevision, "restore runs once")
        restored.disconnect()

        // The scoped URL must be passed through unchanged, even when its identity normalizes.
        let scoped = folder.appendingPathComponent(".", isDirectory: true)
        var warningOps = operations(folder: folder)
        warningOps.load = { url, previous in
            try check(url == scoped, "load receives original selected URL")
            return try LedgerFiles.loadComplete(folder: url, previous: previous)
        }
        warningOps.bookmark = { url in
            try check(url == scoped, "bookmark receives original selected URL")
            throw LedgerFileError("Synthetic bookmark creation failure")
        }
        let warning = LedgerStore(defaults: defaults, operations: warningOps)
        await warning.connect(scoped)
        try check(warning.state == .ready && warning.errorMessage != nil, "bookmark warning does not make document stale")
        let warningID = warning.sourceID
        await warning.refresh()
        try check(warning.errorMessage != nil && warning.sourceID == warningID, "same-source refresh retains failed bookmark renewal intention")
        warning.disconnect()
    }

    @MainActor static func realFiles(defaults: UserDefaults, folder: URL, workspace: URL) async throws {
        let store = LedgerStore(defaults: defaults, operations: operations(folder: folder))
        await store.connect(folder)
        try check(store.state == .ready && store.canWrite && store.document?.transactions.count == 1, "complete open")
        let id = store.sourceID
        let revision = store.revision
        await store.refresh()
        try check(store.revision == revision && store.sourceID == id, "unchanged complete read reuses revision")
        let root = folder.appendingPathComponent("ledger.beancount")
        let included = folder.appendingPathComponent("entries/one.bean")
        try Data((rootText + "\n; external comment\n").utf8).write(to: root)
        await store.refresh()
        try check(store.revision == revision + 1 && store.sourceID == id, "exact byte changes publish one revision")
        let second = folder.appendingPathComponent("entries/two.bean")
        try Data(transaction.utf8).write(to: second)
        await store.refresh()
        try check(store.document?.transactions.count == 2 && store.revision == revision + 2, "unchanged root still discovers new glob matches")
        try FileManager.default.removeItem(at: second)
        await store.refresh()
        let completeRevision = store.revision
        try FileManager.default.removeItem(at: included)
        await store.refresh()
        guard case .stale = store.state else { throw LedgerFileError("Expected stale after include discovery failure") }
        try check(store.document?.transactions.count == 1 && store.revision == completeRevision && store.folder == folder && store.sourceID == id && !store.canWrite, "include failure retains last complete document and folder")
        let before = try Data(contentsOf: root)
        try await fails(store, .append(path: "ledger.beancount", text: transaction))
        let after = try Data(contentsOf: root)
        try check(before == after && !store.isBusy, "known stale blocks writes")
        try Data(transaction.utf8).write(to: included)
        await store.retry()
        try check(store.state == .ready && store.canWrite && store.revision == completeRevision, "retry same complete bytes recovers without report rebuild")

        try Data((transaction + "\n2025-01-03 unknown-directive\n").utf8).write(to: included)
        await store.refresh()
        try check(store.state == .ready && store.document?.notices.isEmpty == false, "parser notices remain ordinary available first-open semantics")
        try Data(transaction.utf8).write(to: included)
        await store.refresh()
        let saveRevision = store.revision
        try await fails(store, .append(path: "ledger.beancount", text: "invalid draft"))
        try check(store.state == .ready && store.canWrite && store.revision == saveRevision && store.errorMessage == nil, "bad real draft leaves ready state without duplicate modal error")
        try await store.save(.append(path: "ledger.beancount", text: transaction))
        try check(store.document?.transactions.count == 2 && store.revision == saveRevision + 1 && store.sourceID == id, "validated real save publishes candidate")
        await store.refresh()
        try check(store.revision == saveRevision + 1, "unchanged refresh after save reuses candidate fingerprint")
        let source = store.document!.transactions.first(where: { $0.source?.path == "entries/one.bean" })!.source!
        try Data(transaction.replacingOccurrences(of: "3 CAD", with: "4 CAD").utf8).write(to: included)
        try await fails(store, .replace(source: source, text: transaction))
        try check(store.state == .ready && store.canWrite, "optimistic source conflict is not an access failure")
        try FileManager.default.removeItem(at: included)
        try await fails(store, .append(path: "ledger.beancount", text: transaction))
        guard case .stale = store.state else { throw LedgerFileError("Expected stale after access failure during save") }
        try check(!store.canWrite && store.document?.transactions.count == 2 && store.errorMessage == nil, "save fails closed on newly unavailable includes without duplicate modal error")
        try Data(transaction.utf8).write(to: included)
        await store.refresh()
        try FileManager.default.removeItem(at: root)
        await store.refresh()
        guard case .stale = store.state else { throw LedgerFileError("Expected stale on root failure") }
        try check(store.document?.transactions.count == 2 && store.folder == folder, "root failure retains completed source")
        try fixture(folder)

        let missing = workspace.appendingPathComponent("not-yet-created")
        await store.connect(missing)
        guard case .failed = store.state else { throw LedgerFileError("Expected failed different source") }
        try check(store.document == nil && store.folder == nil && store.sourceID != id && !store.canWrite, "failed different folder never shows old source")
        let failedID = store.sourceID
        try fixture(missing)
        await store.retry()
        try check(store.state == .ready && store.folder == missing && store.sourceID == failedID, "retry failed selected URL without another source switch")
        store.disconnect()

        // Diamond include DFS order, partial-file cache reuse, and invalid UTF-8 rejection.
        let diamond = workspace.appendingPathComponent("diamond")
        try FileManager.default.createDirectory(at: diamond, withIntermediateDirectories: true)
        try Data("""
            2024-01-01 open Assets:Test
            2024-01-01 open Expenses:Test
            include "a.bean"
            include "b.bean"
            """.utf8).write(to: diamond.appendingPathComponent("ledger.beancount"))
        try Data("include \"b.bean\"\n\(transaction)\n".utf8).write(to: diamond.appendingPathComponent("a.bean"))
        try Data(transaction.replacingOccurrences(of: "2025-01-02", with: "2025-01-01").utf8).write(to: diamond.appendingPathComponent("b.bean"))
        let diamondStore = LedgerStore(defaults: defaults)
        await diamondStore.connect(diamond, remember: false)
        try check(diamondStore.document?.files == ["ledger.beancount", "a.bean", "b.bean"] &&
                  diamondStore.document?.transactions.count == 2, "diamond include preserves exact DFS order")
        let dRev = diamondStore.revision
        await diamondStore.refresh()
        try check(diamondStore.revision == dRev, "unchanged multi-file refresh reuses snapshot")
        try await diamondStore.save(.append(path: "b.bean", text: transaction.replacingOccurrences(of: "2025-01-02", with: "2025-01-03")))
        try check(diamondStore.document?.transactions.count == 3 && diamondStore.revision == dRev + 1, "incremental save with cached unchanged files publishes")
        try Data([0xFF, 0xFE, 0x00]).write(to: diamond.appendingPathComponent("b.bean"))
        await diamondStore.refresh()
        guard case .stale = diamondStore.state else { throw LedgerFileError("Expected stale on invalid UTF-8 file") }
        diamondStore.disconnect()
    }

    @MainActor static func delayedWork(defaults: UserDefaults, folder: URL, workspace: URL) async throws {
        let gate = ReadGate()
        var ops = operations(folder: folder)
        ops.load = { url, previous in
            try background()
            gate.blockFirstRead()
            return try LedgerFiles.loadComplete(folder: url, previous: previous)
        }
        let store = LedgerStore(defaults: defaults, operations: ops)
        let opening = Task { await store.connect(folder, remember: false) }
        await gate.waitUntilBlocked()
        try check(store.isBusy && store.state == .opening && store.document == nil && !store.canWrite, "delayed first open exposes loading without sample")
        opening.cancel()
        await store.connect(workspace.appendingPathComponent("ignored"), remember: false)
        try await fails(store, .append(path: "ledger.beancount", text: transaction))
        store.disconnect() // Busy work cannot be superseded by an overlapping source mutation.
        gate.release()
        await opening.value
        try check(store.state == .ready && !store.isBusy && store.folder == folder, "cancelled view task completes owned work and ignores overlap")

        let refreshGate = ReadGate(skip: 1)
        ops.load = { url, previous in
            refreshGate.blockFirstRead()
            return try LedgerFiles.loadComplete(folder: url, previous: previous)
        }
        let refreshing = LedgerStore(defaults: defaults, operations: ops)
        await refreshing.connect(folder, remember: false)
        let revision = refreshing.revision
        let sourceID = refreshing.sourceID
        let refresh = Task { await refreshing.refresh() }
        await refreshGate.waitUntilBlocked()
        try check(refreshing.state == .opening && refreshing.document != nil && refreshing.folder == folder && refreshing.sourceID == sourceID && !refreshing.canWrite, "same-source delayed refresh retains completed ledger")
        refreshGate.release()
        await refresh.value
        try check(refreshing.state == .ready && refreshing.revision == revision, "delayed unchanged refresh does not publish")

        let switchGate = ReadGate(skip: 1)
        ops.load = { url, previous in
            switchGate.blockFirstRead()
            return try LedgerFiles.loadComplete(folder: url, previous: previous)
        }
        let switching = LedgerStore(defaults: defaults, operations: ops)
        await switching.connect(folder, remember: false)
        let next = workspace.appendingPathComponent("next")
        try fixture(next)
        let change = Task { await switching.connect(next, remember: false) }
        await switchGate.waitUntilBlocked()
        try check(switching.state == .opening && switching.document == nil && switching.folder == nil, "different folder clears old source before delayed read")
        switchGate.release()
        await change.value
        try check(switching.state == .ready && switching.folder == next, "different folder publishes only its own document")
    }
}

/// A one-shot synchronous worker gate with an async arrival signal: no sleeps or timing guesses.
private final class ReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var remaining: Int
    private var blocked = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(skip: Int = 0) { remaining = skip }

    func blockFirstRead() {
        lock.lock()
        if remaining > 0 { remaining -= 1; lock.unlock(); return }
        if blocked { lock.unlock(); return }
        blocked = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
        semaphore.wait()
    }

    func waitUntilBlocked() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if blocked { lock.unlock(); continuation.resume() }
            else { self.continuation = continuation; lock.unlock() }
        }
    }

    func release() { semaphore.signal() }
}
