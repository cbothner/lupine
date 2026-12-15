import Foundation

struct PendingImportFile: Identifiable, Hashable, Sendable {
    let id: UUID
    let fileURL: URL
    let displayName: String
    let stagingDirectory: URL

    func cleanup() {
        try? FileManager.default.removeItem(at: stagingDirectory)
    }
}

/// Shared App Group inbox and local staging for files arriving via Share Sheet, Open-In, or in-app picker.
enum LedgerImportInbox {
    static let appGroupID = "group.com.cameronbothner.lupine"
    static let urlScheme = "lupine-import"
    private static let inboxFolderName = "ImportInbox"

    struct Manifest: Codable, Sendable {
        var id: String
        var filename: String
        var createdAt: Date
    }

    static var sharedInboxDirectory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(inboxFolderName, isDirectory: true)
    }

    /// Parses a `lupine-import://inbox/<id>` handoff URL and returns the inbox item ID if matched.
    static func inboxID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == urlScheme else { return nil }
        if url.host?.lowercased() == "inbox" {
            let trimmed = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    /// Moves a queued item from the shared App Group inbox into app-private temp staging.
    static func consumePendingInboxItem(id: String? = nil) -> PendingImportFile? {
        guard let inbox = sharedInboxDirectory else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: inbox.path) else { return nil }

        cleanupStaleItems(in: inbox)

        let targetDir: URL?
        if let id, !id.contains("/"), !id.contains("..") {
            let exact = inbox.appendingPathComponent(id, isDirectory: true)
            targetDir = fm.fileExists(atPath: exact.path) ? exact : nil
        } else {
            let candidates = (try? fm.contentsOfDirectory(
                at: inbox,
                includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey],
                options: .skipsHiddenFiles
            )) ?? []
            targetDir = candidates
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
                .sorted { lhs, rhs in
                    let lDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                    let rDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                    return lDate < rDate
                }
                .first
        }

        guard let itemDir = targetDir else { return nil }
        defer { try? fm.removeItem(at: itemDir) }

        let manifestURL = itemDir.appendingPathComponent("manifest.json", isDirectory: false)
        let sourceFile: URL
        let filename: String

        if let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(Manifest.self, from: data) {
            let safeName = URL(fileURLWithPath: manifest.filename).lastPathComponent
            let candidate = itemDir.appendingPathComponent(safeName, isDirectory: false)
            guard fm.fileExists(atPath: candidate.path) else { return nil }
            sourceFile = candidate
            filename = safeName
        } else if let first = (try? fm.contentsOfDirectory(at: itemDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
            .first(where: { $0.lastPathComponent != "manifest.json" }) {
            sourceFile = first
            filename = first.lastPathComponent
        } else {
            return nil
        }

        return try? stageBytes(Data(contentsOf: sourceFile), filename: filename)
    }

    /// Copies an incoming external file URL (from Open-In or Files picker) into local temp staging.
    static func stageExternalFile(at url: URL) throws -> PendingImportFile {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinated in
            readResult = Result { try Data(contentsOf: coordinated) }
        }
        if let coordinationError { throw coordinationError }
        guard let readResult else { throw LedgerFileError("Could not read the shared file.") }
        let bytes = try readResult.get()
        let name = url.lastPathComponent.isEmpty ? "import-file" : url.lastPathComponent
        return try stageBytes(bytes, filename: name)
    }

    static func stageBytes(_ data: Data, filename: String) throws -> PendingImportFile {
        let id = UUID()
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lupine-import-incoming-\(id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let dest = stagingDir.appendingPathComponent(safeName.isEmpty ? "statement" : safeName, isDirectory: false)
        try data.write(to: dest, options: .atomic)
        return PendingImportFile(id: id, fileURL: dest, displayName: dest.lastPathComponent, stagingDirectory: stagingDir)
    }

    private static func cleanupStaleItems(in inbox: URL) {
        let cutoff = Date().addingTimeInterval(-86_400)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: [.creationDateKey],
            options: .skipsHiddenFiles
        ) else { return }
        for entry in entries {
            if let created = (try? entry.resourceValues(forKeys: [.creationDateKey]))?.creationDate, created < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }
}
