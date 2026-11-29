import Foundation

@main
struct LedgerPresentationChecks {
    static func main() {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let older = day.addingTimeInterval(-86_400)
        let newer = day.addingTimeInterval(86_400)
        precondition(LedgerJournalAnchor.fallback(for: nil, surviving: [day]) == nil,
                     "An unpositioned journal must not jump to a day")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: [newer, day, older]) == nil,
                     "A surviving date must not be reset when entries or their source lines change")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: [newer, older]) == older,
                     "A deleted date falls back to the nearest day, preferring older on a tie")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: [newer, older.addingTimeInterval(-86_400)]) == newer,
                     "The nearest surviving day wins regardless of direction")
        precondition(LedgerJournalAnchor.fallback(for: day, surviving: []) == nil,
                     "An empty journal has no replacement target")
        print("Journal date anchor checks passed")
    }
}
