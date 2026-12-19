import Foundation
import Observation
import OSLog

/// Lightweight, privacy-safe, durable diagnostic log for investigating rare loading stalls.
///
/// Normal operations append only to a small in-memory ring buffer (~100 ns, no disk I/O).
/// Entries are persisted to `Application Support/Lupine/diagnostics.log` and `os.Logger`
/// only when an active screen actually stalls past the loading delay threshold, plus a brief
/// follow-up window to capture recovery actions (such as switching tabs).
final class LedgerDiagnostics: @unchecked Sendable {
    static let shared = LedgerDiagnostics()

    private static let logger = Logger(subsystem: "com.cameronbothner.lupine", category: "Diagnostics")
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.cameronbothner.lupine.diagnostics", qos: .utility)
    private let fileURL: URL?
    private let maxEntries: Int
    private let maxBytes: Int
    private let trimToBytes: Int
    private var entries: [String] = []
    private var recoveryWindowUntil: TimeInterval = 0

    init(fileURL: URL? = nil, maxEntries: Int = 150, maxBytes: Int = 192 * 1024, trimToBytes: Int = 128 * 1024) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1024, maxBytes)
        self.trimToBytes = min(max(512, trimToBytes), max(1024, maxBytes))
    }

    static func defaultFileURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Lupine", isDirectory: true)
            .appendingPathComponent("diagnostics.log", isDirectory: false)
    }

    var logURL: URL? { fileURL }

    func record(_ event: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let line = Self.formatLine(event, uptime: now)
        let shouldPersistFollowUp: Bool
        lock.lock()
        entries.append(line)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        shouldPersistFollowUp = now <= recoveryWindowUntil
        lock.unlock()

        if shouldPersistFollowUp {
            Self.logger.notice("[FOLLOWUP] \(line, privacy: .public)")
            appendText("[FOLLOWUP] \(line)\n")
        }
    }

    func persistSnapshot(reason: String, detail: String, recoveryWindowSeconds: TimeInterval = 60) {
        let now = ProcessInfo.processInfo.systemUptime
        let marker = Self.formatLine("\(reason) \(detail)", uptime: now)
        let snapshotLines: [String]
        lock.lock()
        entries.append(marker)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        recoveryWindowUntil = max(recoveryWindowUntil, now + recoveryWindowSeconds)
        snapshotLines = entries
        lock.unlock()

        let header = "=== LUPINE DIAGNOSTICS \(Self.isoTimestamp()) (\(reason)) ==="
        let block = ([header] + snapshotLines + ["=== END \(reason) ==="]).joined(separator: "\n") + "\n\n"
        Self.logger.notice("\(header, privacy: .public)\n\(marker, privacy: .public)")
        appendText(block)
    }

    func flushForTesting() {
        ioQueue.sync {}
    }

    private func appendText(_ text: String) {
        guard let url = fileURL else { return }
        let data = Data(text.utf8)
        let maxBytes = self.maxBytes
        let trimToBytes = self.trimToBytes
        ioQueue.async {
            do {
                let dir = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: url.path) {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    _ = try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                } else {
                    try data.write(to: url, options: .atomic)
                }
                if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let size = attrs[.size] as? Int, size > maxBytes,
                   let existing = try? Data(contentsOf: url), existing.count > trimToBytes {
                    var slice = existing.suffix(trimToBytes)
                    if let newline = slice.firstIndex(of: 10), newline + 1 < slice.endIndex {
                        slice = slice[(newline + 1)...]
                    }
                    try Data(slice).write(to: url, options: .atomic)
                }
            } catch {
                Self.logger.error("Failed writing diagnostics.log: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func formatLine(_ event: String, uptime: TimeInterval) -> String {
        String(format: "%@ (+%.3fs) %@", isoTimestamp(), uptime, event)
    }

    private static func isoTimestamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var t = time_t(tv.tv_sec)
        var tm = tm()
        gmtime_r(&t, &tm)
        let ms = Int(tv.tv_usec / 1000)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
            tm.tm_hour, tm.tm_min, tm.tm_sec, ms
        )
    }
}

/// Thread-safe waiter set guarding cancellation of a shared detached build task.
/// The underlying task is cancelled only once the last active waiter cancels.
private final class LedgerSharedJob<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: Set<UUID> = []
    private var closed = false
    let task: Task<Value?, Never>

    init(task: Task<Value?, Never>) {
        self.task = task
    }

    func register(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !task.isCancelled else { return false }
        waiters.insert(id)
        return true
    }

    func unregister(_ id: UUID, cancelIfEmpty: Bool) {
        let shouldCancel: Bool
        lock.lock()
        let removed = waiters.remove(id) != nil
        if removed && cancelIfEmpty && waiters.isEmpty {
            closed = true
            shouldCancel = true
        } else {
            shouldCancel = false
        }
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }
}

/// Serialized, cancellation-safe background work coordinator shared by statement, journal,
/// budget, and account report views.
///
/// Key invariants:
/// - Identical concurrent requests share one in-flight background task; cancelling one caller
///   (for example a departing view during a source or tab switch) never cancels the build while
///   another caller still waits for it.
/// - An uncancelled `fetch(for:build:)` caller never receives `nil` due to preemption by another
///   caller.
/// - `setTarget(_:build:)` drives an `@Observable` `snapshot` directly from the root view,
///   decoupling initial report delivery from `TabView` / `NavigationStack` appearance churn.
@MainActor @Observable
final class LedgerAsyncBuilder<Request: Hashable & Sendable, Value: Sendable> {
    struct Snapshot: Sendable {
        let request: Request
        let value: Value
    }

    private(set) var snapshot: Snapshot?

    @ObservationIgnored private var cache: Snapshot?
    @ObservationIgnored private var activeJobs: [Request: LedgerSharedJob<Value>] = [:]
    @ObservationIgnored private var serialTail: Task<Void, Never>?
    @ObservationIgnored private var serialTailToken = 0
    @ObservationIgnored private var targetRequest: Request?
    @ObservationIgnored private var targetDriver: Task<Void, Never>?
    @ObservationIgnored private var targetToken = 0
    @ObservationIgnored private let shouldCache: (Request) -> Bool
    @ObservationIgnored private let label: String
    @ObservationIgnored private let diagnostics: LedgerDiagnostics?

    init(label: String = "", diagnostics: LedgerDiagnostics? = nil, shouldCache: @escaping (Request) -> Bool = { _ in true }) {
        self.label = label
        self.diagnostics = diagnostics
        self.shouldCache = shouldCache
    }

    var diagnosticSummary: String {
        "hasSnap=\(snapshot != nil) hasCache=\(cache != nil) hasTarget=\(targetRequest != nil) hasDriver=\(targetDriver != nil) tok=\(targetToken) activeJobs=\(activeJobs.count)"
    }

    /// Drives the observable `snapshot` for the currently active root target without tying its
    /// lifetime to child `TabView` / `NavigationStack` appearance events.
    func setTarget(_ request: Request?, build: (@Sendable () -> Value)?) {
        diagnostics?.record("RC[\(label)] setTarget hasReq=\(request != nil) sameTarget=\(targetRequest == request) sameSnap=\(snapshot?.request == request) hasDriver=\(targetDriver != nil)")
        guard let request, let build else {
            targetRequest = nil
            targetToken += 1
            targetDriver?.cancel()
            targetDriver = nil
            return
        }

        if targetRequest == request {
            if snapshot?.request == request { return }
            if targetDriver != nil { return }
        }

        targetRequest = request
        targetToken += 1
        let token = targetToken

        if snapshot?.request == request {
            targetDriver?.cancel()
            targetDriver = nil
            return
        }

        if shouldCache(request), let cache, cache.request == request {
            diagnostics?.record("RC[\(label)] setTarget cacheHit tok=\(token)")
            targetDriver?.cancel()
            targetDriver = nil
            snapshot = cache
            return
        }

        let previousDriver = targetDriver
        let start = ProcessInfo.processInfo.systemUptime
        diagnostics?.record("RC[\(label)] setTarget launch tok=\(token) prev=\(previousDriver != nil)")
        let driver = Task { [weak self] in
            guard let self else { return }
            let value = await self.fetch(for: request, build: build)
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            self.diagnostics?.record("RC[\(self.label)] driver done tok=\(token) cur=\(self.targetToken) cancel=\(Task.isCancelled) val=\(value != nil) match=\(self.targetRequest == request) durMs=\(ms)")
            guard !Task.isCancelled, self.targetToken == token, self.targetRequest == request, let value else { return }
            self.snapshot = Snapshot(request: request, value: value)
            self.diagnostics?.record("RC[\(self.label)] snapshot SET tok=\(token)")
            self.targetDriver = nil
        }
        targetDriver = driver
        previousDriver?.cancel()
    }

    /// Fetches a value on a detached `.userInitiated` task, serializing builds while sharing
    /// in-flight work for identical requests. Returns `nil` only if the calling task is cancelled.
    func fetch(for request: Request, build: @escaping @Sendable () -> Value) async -> Value? {
        while !Task.isCancelled {
            if shouldCache(request), let cache, cache.request == request {
                return cache.value
            }

            let waiterID = UUID()
            let job: LedgerSharedJob<Value>
            var createdTailToken: Int? = nil

            if let existing = activeJobs[request], existing.register(waiterID) {
                job = existing
            } else {
                let previous = serialTail
                let task = Task.detached(priority: .userInitiated) { () -> Value? in
                    _ = await previous?.value
                    guard !Task.isCancelled else { return nil }
                    let value = build()
                    guard !Task.isCancelled else { return nil }
                    return value
                }
                let created = LedgerSharedJob(task: task)
                _ = created.register(waiterID)
                activeJobs[request] = created
                serialTailToken += 1
                let tailToken = serialTailToken
                createdTailToken = tailToken
                serialTail = Task.detached(priority: .userInitiated) {
                    _ = await task.value
                }
                job = created
            }

            let value = await withTaskCancellationHandler {
                await job.task.value
            } onCancel: {
                job.unregister(waiterID, cancelIfEmpty: true)
            }
            job.unregister(waiterID, cancelIfEmpty: false)

            if activeJobs[request] === job {
                activeJobs.removeValue(forKey: request)
            }
            if let createdTailToken, serialTailToken == createdTailToken {
                serialTail = nil
            }

            if Task.isCancelled { return nil }
            if let value {
                if shouldCache(request) {
                    cache = Snapshot(request: request, value: value)
                }
                return value
            }
            // The shared job was cancelled externally while this caller stayed active; rebuild.
        }
        return nil
    }

    /// Drops cached state and cancels targets that do not satisfy `keep`, safe regardless of
    /// SwiftUI `.onChange` ordering during rapid source switches.
    func prune(keeping keep: (Request) -> Bool) {
        var droppedTarget = false
        var droppedSnap = false
        var droppedCache = false
        if let targetRequest, !keep(targetRequest) {
            self.targetRequest = nil
            targetToken += 1
            targetDriver?.cancel()
            targetDriver = nil
            droppedTarget = true
        }
        if let snapshot, !keep(snapshot.request) {
            self.snapshot = nil
            droppedSnap = true
        }
        if let cache, !keep(cache.request) {
            self.cache = nil
            droppedCache = true
        }
        diagnostics?.record("RC[\(label)] prune target=\(droppedTarget) snap=\(droppedSnap) cache=\(droppedCache)")
    }
}
