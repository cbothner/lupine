import Foundation

/// Search the current ledger's names without walking its transactions on every keystroke.
struct LedgerEntrySuggestions {
    static let visibleLimit = 4

    private struct Name {
        let value: String
        let primary: String
        let path: String
        let readable: String

        init(_ value: String, account: Bool = false, tag: Bool = false) {
            self.value = value
            path = LedgerEntrySuggestions.key(value)
            if account {
                primary = LedgerEntrySuggestions.key(LedgerAccountNames.short(value))
                readable = LedgerEntrySuggestions.key(LedgerAccountNames.breadcrumb(value))
            } else if tag {
                primary = LedgerEntrySuggestions.key(String(value.dropFirst()))
                readable = primary
            } else {
                primary = path
                readable = path
            }
        }

        func rank(_ query: String, words: [Substring]) -> Int? {
            if primary == query || path == query || readable == query { return 0 }
            if primary.hasPrefix(query) { return 1 }
            if path.hasPrefix(query) || readable.hasPrefix(query) { return 2 }
            if !words.isEmpty, words.allSatisfy({ path.contains($0) || readable.contains($0) }) { return 3 }
            return nil
        }
    }

    private let payees: [Name]
    private let accounts: [Name]
    private let tags: [Name]
    private let accountDetails: [String: LedgerAccount]

    init(document: LedgerDocument) {
        var seenPayees: Set<String> = []
        var recentPayees: [Name] = []
        var seenAccounts: Set<String> = []
        var orderedAccounts: [String] = []
        var seenTags: Set<String> = []
        var recentTags: [Name] = []
        // Booked transactions are oldest first.
        for transaction in document.transactions.reversed() {
            let payee = transaction.payee.trimmingCharacters(in: .whitespacesAndNewlines)
            if !payee.isEmpty, seenPayees.insert(Self.key(payee)).inserted { recentPayees.append(Name(payee)) }
            for tag in transaction.tags {
                if seenTags.insert(Self.key(tag)).inserted { recentTags.append(Name(tag, tag: true)) }
            }
            for posting in transaction.postings where document.accounts[posting.account] != nil {
                if seenAccounts.insert(posting.account).inserted { orderedAccounts.append(posting.account) }
            }
        }
        orderedAccounts += document.accounts.keys.filter { !seenAccounts.contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        payees = recentPayees
        accounts = orderedAccounts.map { Name($0, account: true) }
        tags = recentTags
        accountDetails = document.accounts
    }

    func payeeMatches(_ text: String) -> [String] {
        Self.matches(payees, text: text)
    }

    func tagMatches(_ text: String) -> [String] {
        Self.matches(tags, text: text)
    }

    func accountMatches(_ text: String, on date: Date) -> [String] {
        let day = LedgerDates.calendar.startOfDay(for: date)
        return Self.matches(accounts, text: text) { [accountDetails] in accountDetails[$0]?.isOpen(on: day) == true }
    }

    private static func matches(_ names: [Name], text: String, eligible: @escaping (String) -> Bool = { _ in true }) -> [String] {
        let query = key(text)
        let words = query.split { $0.isWhitespace || $0 == ":" || $0 == "›" }
        guard !query.isEmpty else { return Array(names.lazy.filter { eligible($0.value) }.prefix(visibleLimit).map(\.value)) }
        // Keep recency as the tiebreaker and don't sort the whole candidate list while typing.
        var results = Array(repeating: [String](), count: 4)
        for name in names {
            guard let rank = name.rank(query, words: words), results[rank].count < visibleLimit, eligible(name.value) else { continue }
            results[rank].append(name.value)
            if rank == 0, results[0].count == visibleLimit { break }
        }
        return Array(results.joined().prefix(visibleLimit))
    }

    private static func key(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
