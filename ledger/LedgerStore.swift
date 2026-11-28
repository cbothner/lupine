import Foundation
import Observation

@MainActor @Observable
final class LedgerStore {
    private(set) var document: LedgerDocument { didSet { revision += 1 } }
    private(set) var revision = 0
    private(set) var isBusy = false
    private(set) var folder: URL?
    var errorMessage: String?
    var isSample: Bool { folder == nil }

    @ObservationIgnored private var sample: Data
    @ObservationIgnored private var started = false
    @ObservationIgnored private let bookmarkKey = "ledger.folder-bookmark"

    init() {
        let sample = SampleLedger.text(today: LedgerDates.calendar.startOfDay(for: .now))
        self.sample = sample
        self.document = SampleLedger.load(sample)
    }

    func restore() async {
        guard !started else { return }
        started = true
        guard let bookmark = UserDefaults.standard.data(forKey: bookmarkKey) else { return }
        do {
            let saved = try LedgerFiles.resolve(bookmark)
            await connect(saved.folder, remember: saved.stale)
        } catch {
            errorMessage = "The saved folder is unavailable. Open it again from Files."
        }
    }

    func connect(_ selected: URL, remember: Bool = true) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let (loaded, bookmark) = try await Task.detached(priority: .userInitiated) {
                let loaded = try LedgerFiles.load(folder: selected)
                return (loaded, remember ? try? LedgerFiles.bookmark(for: selected) : nil)
            }.value
            document = loaded
            folder = selected
            if remember {
                UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
                if bookmark == nil { errorMessage = "The ledger is open, but folder access could not be remembered." }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refresh() async {
        guard let folder, !isBusy else { return }
        await connect(folder, remember: false)
    }

    func disconnect() {
        guard !isBusy else { return }
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        folder = nil
        document = SampleLedger.load(sample)
    }

    func save(_ change: LedgerFiles.Change) async throws {
        guard !isBusy else { throw LedgerFileError("The ledger is busy. Try again in a moment.") }
        isBusy = true
        defer { isBusy = false }
        if let folder {
            let before = document
            document = try await Task.detached(priority: .userInitiated) {
                try LedgerFiles.save(change, in: folder, document: before)
            }.value
        } else {
            // The demo is intentionally transient, including edits.
            var bytes = sample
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
            sample = bytes
            document = updated
        }
    }
}
