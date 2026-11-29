import Foundation

/// Journal scroll identity is a day, never a source line that an edit can move.
enum LedgerJournalAnchor {
    /// Only intervene when the visible day was deleted. Keep surviving anchors untouched.
    /// Equal-distance ties prefer the older day, following the journal's reading direction.
    static func fallback(for anchor: Date?, surviving dates: [Date]) -> Date? {
        guard let anchor, !dates.contains(anchor) else { return nil }
        return dates.min {
            let left = abs($0.timeIntervalSince(anchor))
            let right = abs($1.timeIntervalSince(anchor))
            return left == right ? $0 < $1 : left < right
        }
    }
}
