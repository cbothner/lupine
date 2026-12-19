import Foundation

struct StoreChecks {
    static let folderBookmarkKey = "lupine.folder-bookmark"
    static let fileBookmarkKey = "lupine.file-bookmark"
    static let rootPathKey = "lupine.root-path"
    static let bookmarkKey = folderBookmarkKey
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
        try await customPrimaryFile(defaults: defaults, workspace: workspace)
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
            return try LedgerFiles.loadComplete(at: $0, previous: $1)
        }
        operations.save = {
            try background()
            return try LedgerFiles.saveComplete($0, at: $1, document: $2)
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
        warningOps.load = { location, previous in
            try check(location.accessURL == scoped, "load receives original selected URL")
            return try LedgerFiles.loadComplete(at: location, previous: previous)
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
        ops.load = { location, previous in
            try background()
            gate.blockFirstRead()
            return try LedgerFiles.loadComplete(at: location, previous: previous)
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
        ops.load = { location, previous in
            refreshGate.blockFirstRead()
            return try LedgerFiles.loadComplete(at: location, previous: previous)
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
        ops.load = { location, previous in
            switchGate.blockFirstRead()
            return try LedgerFiles.loadComplete(at: location, previous: previous)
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

    @MainActor static func customPrimaryFile(defaults: UserDefaults, workspace: URL) async throws {
        // 1. Single-file ledger with any filename saves a file bookmark and supports editing & restore.
        let soloDir = workspace.appendingPathComponent("solo", isDirectory: true)
        try FileManager.default.createDirectory(at: soloDir, withIntermediateDirectories: true)
        let soloFile = soloDir.appendingPathComponent("finances.beancount", isDirectory: false)
        try Data("""
            2024-01-01 open Assets:Test
            2024-01-01 open Expenses:Test
            \(transaction)
            """.utf8).write(to: soloFile)

        var soloOps = operations(folder: soloFile)
        soloOps.resolve = { _ in
            try background()
            return (soloFile, false)
        }
        soloOps.bookmark = { url in
            try background()
            try check(url == soloFile, "single-file bookmark targets primary file")
            return Data("solo-bookmark".utf8)
        }
        let soloStore = LedgerStore(defaults: defaults, operations: soloOps)
        await soloStore.connectFile(soloFile)
        try check(soloStore.state == .ready && soloStore.folder == nil && soloStore.rootFile == soloFile &&
                  soloStore.document?.root == "finances.beancount" && soloStore.document?.files == ["finances.beancount"],
                  "single-file custom name opens without folder grant")
        try check(defaults.data(forKey: fileBookmarkKey) == Data("solo-bookmark".utf8) &&
                  defaults.data(forKey: folderBookmarkKey) == nil &&
                  defaults.string(forKey: rootPathKey) == nil,
                  "single-file ledger stores file bookmark only")
        try await soloStore.save(.append(path: "finances.beancount", text: transaction.replacingOccurrences(of: "2025-01-02", with: "2025-01-04")))
        try check(soloStore.document?.transactions.count == 2, "single-file save appends to picked file")

        let restoredSolo = LedgerStore(defaults: defaults, operations: soloOps)
        await restoredSolo.restore()
        try check(restoredSolo.state == .ready && restoredSolo.rootFile == soloFile &&
                  restoredSolo.document?.transactions.count == 2,
                  "restore reopens single-file bookmark")

        // Simulated sandbox permission denial when an include is added externally retains last document.
        var denyIncludeOps = soloOps
        denyIncludeOps.load = { location, _ in
            try background()
            guard case .file(let file) = location else {
                throw LedgerFileError("Expected file location")
            }
            throw LedgerNeedsFolderAccessError(file: file, message: "Needs folder access")
        }
        let needsAccessStore = LedgerStore(defaults: defaults, operations: denyIncludeOps)
        await needsAccessStore.connectFile(soloFile, remember: false)
        guard case .needsFolderAccess(let deniedReq) = needsAccessStore.state else {
            throw LedgerFileError("Expected needsFolderAccess on permission-denied include")
        }
        try check(deniedReq.fileName == "finances.beancount" && deniedReq.folderName == "solo" && needsAccessStore.document == nil,
                  "needsFolderAccess reports exact file and folder names")

        // When already open, transitioning to needsFolderAccess retains the loaded document.
        let soloRev = restoredSolo.revision
        await restoredSolo.connectFile(soloFile, remember: false)
        try check(restoredSolo.state == .ready && restoredSolo.revision == soloRev, "unchanged single-file refresh keeps revision")
        var upgradeOps = soloOps
        let shouldRequireFolder = AtomicFlag()
        upgradeOps.load = { location, previous in
            if shouldRequireFolder.get(), case .file(let file) = location {
                throw LedgerNeedsFolderAccessError(file: file, message: "Folder needed after include added")
            }
            return try LedgerFiles.loadComplete(at: location, previous: previous)
        }
        let upgrading = LedgerStore(defaults: defaults, operations: upgradeOps)
        await upgrading.connectFile(soloFile, remember: false)
        shouldRequireFolder.set(true)
        await upgrading.refresh()
        guard case .needsFolderAccess = upgrading.state else {
            throw LedgerFileError("Expected needsFolderAccess on refresh after include added")
        }
        try check(upgrading.document?.transactions.count == 2 && !upgrading.canWrite, "refresh needing folder retains document and locks writes")

        // 2. Nested primary file with ../ include requires granting a covering parent folder.
        let parent = workspace.appendingPathComponent("parent", isDirectory: true)
        let ledgers = parent.appendingPathComponent("ledgers", isDirectory: true)
        let entries = ledgers.appendingPathComponent("entries", isDirectory: true)
        let shared = parent.appendingPathComponent("shared", isDirectory: true)
        let wrong = workspace.appendingPathComponent("wrong", isDirectory: true)
        try FileManager.default.createDirectory(at: entries, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wrong, withIntermediateDirectories: true)

        let mainFile = ledgers.appendingPathComponent("main.beancount", isDirectory: false)
        let businessFile = ledgers.appendingPathComponent("business.beancount", isDirectory: false)
        try Data("""
            2024-01-01 open Assets:Test
            2024-01-01 open Expenses:Test
            include "../shared/prices.beancount"
            include "entries/*.bean"
            """.utf8).write(to: mainFile)
        try Data("2025-01-01 price USD 1.40 CAD\n".utf8).write(to: shared.appendingPathComponent("prices.beancount"))
        try Data(transaction.utf8).write(to: entries.appendingPathComponent("one.bean"))
        try Data("""
            2024-01-01 open Assets:Biz
            2024-01-01 open Expenses:Biz
            2025-01-05 * "Client"
              Assets:Biz  100 CAD
              Expenses:Biz  -100 CAD
            """.utf8).write(to: businessFile)

        var nestedOps = operations(folder: parent)
        nestedOps.resolve = { _ in
            try background()
            return (parent, false)
        }
        nestedOps.bookmark = { url in
            try background()
            return Data("folder:\(url.lastPathComponent)".utf8)
        }
        let nestedStore = LedgerStore(defaults: defaults, operations: nestedOps)
        await nestedStore.connectFile(mainFile)
        guard case .needsFolderAccess(let nestedReq) = nestedStore.state else {
            throw LedgerFileError("Expected needsFolderAccess for ../ include outside file parent directory")
        }
        try check(nestedReq.fileName == "main.beancount" &&
                  nestedReq.folderName == "parent" &&
                  nestedReq.primaryRelativePath == "ledgers/main.beancount" &&
                  nestedReq.includes == ["../shared/prices.beancount", "entries/*.bean"],
                  "nested needsFolderAccess computes exact parent folder and includes")

        // Wrong folder doesn't contain main.beancount.
        await nestedStore.grantFolder(wrong)
        guard case .needsFolderAccess(let wrongReq) = nestedStore.state else {
            throw LedgerFileError("Expected needsFolderAccess when granting unrelated folder")
        }
        try check(wrongReq.folderName == "parent" && wrongReq.issue?.contains("doesn’t contain") == true,
                  "wrong folder keeps targeting parent and explains mismatch")

        // Folder containing main.beancount but not ../shared/prices.beancount keeps asking for parent.
        await nestedStore.grantFolder(ledgers)
        guard case .needsFolderAccess(let tooNarrowReq) = nestedStore.state else {
            throw LedgerFileError("Expected needsFolderAccess when granted folder misses ../ include")
        }
        try check(tooNarrowReq.folderName == "parent" && tooNarrowReq.issue?.contains("../shared/prices.beancount") == true,
                  "too-narrow folder targets parent and names escaping include")

        // Test displayTrail formatting for iCloud Drive and On My iPhone paths.
        let iCloudURL = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Personal/Finances", isDirectory: true)
        try check(LedgerFiles.displayTrail(for: iCloudURL) == "iCloud Drive › Personal › Finances", "iCloud Drive displayTrail")
        let deepICloudURL = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/A/B/C/Finances", isDirectory: true)
        try check(LedgerFiles.displayTrail(for: deepICloudURL) == "iCloud Drive › … › C › Finances", "deep iCloud Drive displayTrail")

        // Parent folder covers both main.beancount and ../shared/prices.beancount.
        await nestedStore.grantFolder(parent)
        try check(nestedStore.state == .ready &&
                  nestedStore.document?.root == "ledgers/main.beancount" &&
                  nestedStore.document?.files == ["ledgers/main.beancount", "shared/prices.beancount", "ledgers/entries/one.bean"] &&
                  nestedStore.document?.prices.count == 1 &&
                  nestedStore.document?.transactions.count == 1,
                  "granting parent folder follows ../ and glob includes")
        try check(defaults.data(forKey: folderBookmarkKey) == Data("folder:parent".utf8) &&
                  defaults.string(forKey: rootPathKey) == "ledgers/main.beancount" &&
                  defaults.data(forKey: fileBookmarkKey) == nil,
                  "folder grant persists folder bookmark and root path")

        let mainSourceID = nestedStore.sourceID
        try await nestedStore.save(.append(path: "ledgers/main.beancount", text: transaction.replacingOccurrences(of: "2025-01-02", with: "2025-01-06")))
        try check(nestedStore.document?.transactions.count == 2, "save appends to nested custom root file")

        // Restore from persisted folder bookmark + root-path.
        let restoredNested = LedgerStore(defaults: defaults, operations: nestedOps)
        await restoredNested.restore()
        try check(restoredNested.state == .ready &&
                  restoredNested.document?.root == "ledgers/main.beancount" &&
                  restoredNested.document?.transactions.count == 2,
                  "restore reopens nested custom root path")

        // Switching to another file in the same folder resets sourceID and loads the new file.
        await nestedStore.connectFile(businessFile)
        try check(nestedStore.state == .ready &&
                  nestedStore.sourceID != mainSourceID &&
                  nestedStore.document?.root == "ledgers/business.beancount" &&
                  nestedStore.document?.files == ["ledgers/business.beancount"] &&
                  defaults.string(forKey: rootPathKey) == "ledgers/business.beancount",
                  "switching primary file in same folder switches source and persists new root path")

        // Legacy folder-bookmark without root-path still opens ledger.beancount.
        let legacyFolder = workspace.appendingPathComponent("legacy", isDirectory: true)
        try fixture(legacyFolder)
        defaults.set(Data("legacy".utf8), forKey: folderBookmarkKey)
        defaults.removeObject(forKey: rootPathKey)
        defaults.removeObject(forKey: fileBookmarkKey)
        let legacyStore = LedgerStore(defaults: defaults, operations: operations(folder: legacyFolder))
        await legacyStore.restore()
        try check(legacyStore.state == .ready && legacyStore.document?.root == "ledger.beancount",
                  "legacy folder bookmark defaults to ledger.beancount")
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

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ next: Bool) {
        lock.lock()
        value = next
        lock.unlock()
    }
}
