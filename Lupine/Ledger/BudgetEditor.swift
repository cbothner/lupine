import Foundation

enum LedgerBudgetAllocation: Hashable, Sendable {
    case fixed(LedgerAmount)
    case auto
}

enum LedgerBudgetEditScope: Hashable, Sendable {
    case singleMonth
    case ongoing
}

struct LedgerBudgetEdit: Hashable, Sendable {
    var path: String
    var account: String
    var month: LedgerYearMonth
    var scope: LedgerBudgetEditScope
    var allocation: LedgerBudgetAllocation
}

enum LedgerBudgetEditor {
    private struct Interval: Equatable {
        var start: LedgerYearMonth
        var end: LedgerBudgetRepeatEnd

        func overlaps(_ other: Interval) -> Bool {
            end >= .month(other.start) && other.end >= .month(start)
        }

        func intersection(_ other: Interval) -> Interval? {
            guard overlaps(other) else { return nil }
            return Interval(start: max(start, other.start), end: min(end, other.end))
        }

        func subtracting(_ removed: Interval) -> (left: Interval?, right: Interval?) {
            guard overlaps(removed) else { return (self, nil) }
            let left: Interval? = start < removed.start
                ? Interval(start: start, end: min(end, .month(removed.start.previous)))
                : nil
            let right: Interval?
            if case .month(let removedEnd) = removed.end, end > .month(removedEnd) {
                right = Interval(start: max(start, removedEnd.next), end: end)
            } else {
                right = nil
            }
            return (left, right)
        }
    }

    private struct Spec: Equatable {
        var date: Date
        var start: LedgerYearMonth
        var end: LedgerBudgetRepeatEnd
        var kind: LedgerBudgetDirective.Kind

        var interval: Interval { Interval(start: start, end: end) }

        init(date: Date, start: LedgerYearMonth, end: LedgerBudgetRepeatEnd, kind: LedgerBudgetDirective.Kind) {
            self.date = date
            self.start = start
            self.end = end
            self.kind = kind
        }

        init(start: LedgerYearMonth, end: LedgerBudgetRepeatEnd, kind: LedgerBudgetDirective.Kind) {
            self.date = start.firstDay
            self.start = start
            self.end = end
            self.kind = kind
        }
    }

    private enum MatchRole {
        case exact
        case wildcardMatching
        case wildcardExcluding
        case unrelated
    }

    private struct IndexedDirective {
        let directive: LedgerBudgetDirective
        let source: LedgerSource
        let role: MatchRole
    }

    static func apply(_ edit: LedgerBudgetEdit, to data: Data, format: LedgerFormat) throws -> Data {
        guard Beancount.validAccount(edit.account) else {
            throw LedgerFileError("Invalid envelope account: \(edit.account).")
        }
        if case .fixed(let amount) = edit.allocation {
            guard !amount.number.isNaN, Beancount.validCurrency(amount.currency) else {
                throw LedgerFileError("Invalid allocation amount.")
            }
        }

        let newline = data.range(of: Data([13, 10])) != nil ? "\r\n" : "\n"
        let parsed = Beancount.parse(data, path: edit.path)
        let editInterval = Interval(start: edit.month, end: edit.scope == .ongoing ? .forever : .month(edit.month))

        let indexed: [IndexedDirective] = parsed.document.budget.directives.compactMap { directive in
            guard let source = directive.source else { return nil }
            let role = classify(directive, account: edit.account)
            return IndexedDirective(directive: directive, source: source, role: role)
        }.sorted { $0.source.bytes.lowerBound < $1.source.bytes.lowerBound }

        // Track replacement specs for each directive index that we touch.
        var replacements: [Int: [Spec]] = [:]
        var coveredAutoIntervals: [Interval] = []
        var exactOverlapAnchor: Int?
        var exactLastAnchor: Int?
        var wildcardAnchor: Int?

        for (idx, item) in indexed.enumerated() {
            let d = item.directive
            let dInterval = Interval(start: d.month, end: d.effectiveEnd)

            switch item.role {
            case .unrelated:
                continue

            case .exact:
                exactLastAnchor = idx
                if dInterval.overlaps(editInterval) {
                    exactOverlapAnchor = idx
                    let (left, right) = dInterval.subtracting(editInterval)
                    var remaining: [Spec] = []
                    if let left {
                        remaining.append(Spec(date: d.date, start: left.start, end: left.end, kind: d.kind))
                    }
                    if let right {
                        remaining.append(Spec(start: right.start, end: right.end, kind: d.kind))
                    }
                    replacements[idx] = remaining
                }

            case .wildcardMatching:
                guard case .allocateFill(let pattern) = d.kind else { continue }
                guard let overlap = dInterval.intersection(editInterval) else { continue }
                wildcardAnchor = idx
                switch edit.allocation {
                case .fixed:
                    let (left, right) = dInterval.subtracting(editInterval)
                    var parts: [Spec] = []
                    if let left {
                        parts.append(Spec(date: d.date, start: left.start, end: left.end, kind: d.kind))
                    }
                    let excludedPattern = excludingAccount(edit.account, from: pattern)
                    let midDate = overlap.start == d.month ? d.date : overlap.start.firstDay
                    parts.append(Spec(date: midDate, start: overlap.start, end: overlap.end, kind: .allocateFill(pattern: excludedPattern)))
                    if let right {
                        parts.append(Spec(start: right.start, end: right.end, kind: d.kind))
                    }
                    replacements[idx] = parts

                case .auto:
                    coveredAutoIntervals.append(overlap)
                }

            case .wildcardExcluding:
                guard case .allocateFill(let pattern) = d.kind else { continue }
                guard edit.allocation == .auto, let overlap = dInterval.intersection(editInterval) else { continue }
                wildcardAnchor = idx
                let (left, right) = dInterval.subtracting(editInterval)
                var parts: [Spec] = []
                if let left {
                    parts.append(Spec(date: d.date, start: left.start, end: left.end, kind: d.kind))
                }
                let restoredPattern = includingAccountBack(edit.account, in: pattern)
                let midDate = overlap.start == d.month ? d.date : overlap.start.firstDay
                parts.append(Spec(date: midDate, start: overlap.start, end: overlap.end, kind: .allocateFill(pattern: restoredPattern)))
                if let right {
                    parts.append(Spec(start: right.start, end: right.end, kind: d.kind))
                }
                replacements[idx] = parts
                coveredAutoIntervals.append(overlap)
            }
        }

        // Compute new specs to insert for editInterval
        var newSpecs: [Spec] = []
        switch edit.allocation {
        case .fixed(let amount):
            newSpecs = [Spec(start: editInterval.start, end: editInterval.end, kind: .allocate(account: edit.account, amount: amount))]
        case .auto:
            let uncovered = subtractIntervals(from: editInterval, removing: coveredAutoIntervals)
            let exactPattern = "^\(edit.account)$"
            newSpecs = uncovered.map { Spec(start: $0.start, end: $0.end, kind: .allocateFill(pattern: exactPattern)) }
        }

        // Place new specs into the most natural existing anchor, or append at EOF
        let anchor = exactOverlapAnchor ?? exactLastAnchor ?? wildcardAnchor
        var appendAtEOF: [Spec] = []
        if !newSpecs.isEmpty {
            if let anchor {
                var existing = replacements[anchor] ?? [spec(from: indexed[anchor].directive)]
                existing.append(contentsOf: newSpecs)
                replacements[anchor] = existing
            } else {
                appendAtEOF = newSpecs
            }
        }

        // Group directly adjacent directives in the file (no comments or non-newline text between them)
        // when at least one directive in the cluster was modified, so contiguous identical rules coalesce.
        struct Cluster {
            var indices: [Int]
            var bytes: Range<Int>
            var specs: [Spec]
            var hadTrailingNewline: Bool
        }

        var clusters: [Cluster] = []
        var cursor = 0
        while cursor < indexed.count {
            let role = indexed[cursor].role
            guard role != .unrelated else { cursor += 1; continue }
            var run = [cursor]
            var next = cursor + 1
            while next < indexed.count,
                  indexed[next].role != .unrelated,
                  canJoinDirectly(between: indexed[next - 1].source.bytes.upperBound, and: indexed[next].source.bytes.lowerBound, in: data) {
                run.append(next)
                next += 1
            }
            if run.contains(where: { replacements[$0] != nil }) {
                let startByte = indexed[run.first!].source.bytes.lowerBound
                let endByte = indexed[run.last!].source.bytes.upperBound
                let hadTrailing = data[endByte - 1] == 10
                var specs: [Spec] = []
                for idx in run {
                    specs.append(contentsOf: replacements[idx] ?? [spec(from: indexed[idx].directive)])
                }
                let coalesced = coalesce(specs)
                clusters.append(Cluster(indices: run, bytes: startByte ..< endByte, specs: coalesced, hadTrailingNewline: hadTrailing))
            }
            cursor = next
        }

        var output = data
        for cluster in clusters.reversed() {
            let rendered = cluster.specs.map { render($0, format: format, newline: newline) }.joined(separator: newline)
            let chunk: String
            if rendered.isEmpty {
                chunk = ""
            } else {
                chunk = rendered + (cluster.hadTrailingNewline ? newline : "")
            }
            output.replaceSubrange(cluster.bytes, with: chunk.utf8)
        }

        if !appendAtEOF.isEmpty {
            let rendered = coalesce(appendAtEOF).map { render($0, format: format, newline: newline) }.joined(separator: newline)
            let separator = output.isEmpty ? "" : (output.last == 10 ? newline : newline + newline)
            output.append(contentsOf: (separator + rendered + newline).utf8)
        }

        return output
    }

    /// Returns whether `month.next` has a distinct rule from `month` for `account` in `document`.
    /// Used by the editor UI to choose whether edits on the current month default to ongoing or single-month.
    static func nextMonthDiffers(account: String, month: LedgerYearMonth, in document: LedgerDocument, today: Date) -> Bool {
        let report = LedgerBudget.build(document: document, today: today)
        guard let current = report.month(month)?.envelope(for: account),
              let next = report.month(month.next)?.envelope(for: account) else {
            return false
        }
        if current.isAuto != next.isAuto { return true }
        if current.isAuto { return false }
        return current.explicitAllocation != next.explicitAllocation
    }

    static func formatAmount(_ amount: LedgerAmount, format: LedgerFormat) -> String {
        let configured = format.places[amount.currency] ?? format.places["*"]
        let minPlaces = configured ?? (LedgerFormat.isMoney(amount.currency) ? 2 : 0)
        let actualPlaces = max(0, -amount.number.exponent)
        let places = max(minPlaces, actualPlaces)
        let style = Decimal.FormatStyle.number
            .grouping(.never)
            .precision(.fractionLength(places))
            .locale(Locale(identifier: "en_US_POSIX"))
        return "\(amount.number.formatted(style)) \(amount.currency)"
    }

    // MARK: - Helpers

    private static func spec(from directive: LedgerBudgetDirective) -> Spec {
        Spec(date: directive.date, start: directive.month, end: directive.effectiveEnd, kind: directive.kind)
    }

    private static func classify(_ directive: LedgerBudgetDirective, account: String) -> MatchRole {
        switch directive.kind {
        case .allocate(let target, _):
            return target == account ? .exact : .unrelated
        case .allocateFill(let pattern):
            if let exact = LedgerBudget.exactAccount(fromPattern: pattern) {
                return exact == account ? .exact : .unrelated
            }
            if let regex = LedgerBudget.AnchorRegex(pattern), regex.matches(account) {
                return .wildcardMatching
            }
            let parsed = parseNegatedWildcard(pattern)
            if parsed.excluded.contains(account) {
                return .wildcardExcluding
            }
            return .unrelated
        case .incomeOverride:
            return .unrelated
        }
    }

    private static func canJoinDirectly(between end: Int, and start: Int, in data: Data) -> Bool {
        guard end <= start else { return false }
        if end == start { return true }
        // Only merge adjacent directives if there is literally nothing between them (no blank lines, no comments).
        return false
    }

    private static func coalesce(_ specs: [Spec]) -> [Spec] {
        guard specs.count > 1 else { return specs }
        // Sort by start month, placing wildcard directives before exact directives on the same start month
        let sorted = specs.enumerated().sorted { lhs, rhs in
            if lhs.element.start != rhs.element.start { return lhs.element.start < rhs.element.start }
            let lWild = isWildcard(lhs.element.kind)
            let rWild = isWildcard(rhs.element.kind)
            if lWild != rWild { return lWild }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var merged: [Spec] = []
        for item in sorted {
            if let prevIndex = merged.lastIndex(where: { $0.kind == item.kind }),
               case .month(let prevEnd) = merged[prevIndex].end,
               prevEnd.next == item.start {
                merged[prevIndex].end = item.end
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    private static func isWildcard(_ kind: LedgerBudgetDirective.Kind) -> Bool {
        if case .allocateFill(let pattern) = kind {
            return LedgerBudget.exactAccount(fromPattern: pattern) == nil
        }
        return false
    }

    private static func render(_ spec: Spec, format: LedgerFormat, newline: String) -> String {
        let dateStr = LedgerDates.iso(spec.date)
        let header: String
        switch spec.kind {
        case .allocate(let account, let amount):
            header = "\(dateStr) custom \"envelope\" \"allocate\" \(account) \(formatAmount(amount, format: format))"
        case .allocateFill(let pattern):
            header = "\(dateStr) custom \"envelope\" \"allocate fill\" \(Beancount.quote(pattern))"
        case .incomeOverride(let amount):
            header = "\(dateStr) custom \"envelope\" \"income override\" \(formatAmount(amount, format: format))"
        }
        switch spec.end {
        case .month(let endMonth) where endMonth == spec.start:
            return header
        case .month(let endMonth):
            return header + newline + "  repeat-until: \"\(endMonth.iso)\""
        case .forever:
            return header + newline + "  repeat-until: \"forever\""
        }
    }

    private static func subtractIntervals(from base: Interval, removing: [Interval]) -> [Interval] {
        var remaining = [base]
        for cut in removing {
            remaining = remaining.flatMap { piece -> [Interval] in
                let (left, right) = piece.subtracting(cut)
                return [left, right].compactMap { $0 }
            }
        }
        return remaining
    }

    // MARK: - Wildcard Negative Lookahead Utilities

    private struct ParsedWildcard {
        var excluded: [String]
        var body: String
        var hadAnchorCaret: Bool
    }

    private static func parseNegatedWildcard(_ pattern: String) -> ParsedWildcard {
        if pattern.hasPrefix("^(?!"), let close = pattern.firstIndex(of: ")") {
            let inside = String(pattern[pattern.index(pattern.startIndex, offsetBy: 4)..<close])
            let parts = inside.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            let accounts: [String] = parts.compactMap { part in
                guard part.hasSuffix("$") else { return nil }
                let candidate = String(part.dropLast())
                return Beancount.validAccount(candidate) ? candidate : nil
            }
            if accounts.count == parts.count && !accounts.isEmpty {
                let tail = String(pattern[pattern.index(after: close)...])
                if tail.hasPrefix("(?:") && tail.hasSuffix(")") {
                    return ParsedWildcard(excluded: accounts, body: String(tail.dropFirst(3).dropLast()), hadAnchorCaret: false)
                }
                return ParsedWildcard(excluded: accounts, body: tail, hadAnchorCaret: true)
            }
        }
        if pattern.hasPrefix("^") {
            return ParsedWildcard(excluded: [], body: String(pattern.dropFirst()), hadAnchorCaret: true)
        }
        return ParsedWildcard(excluded: [], body: pattern, hadAnchorCaret: false)
    }

    private static func rebuildWildcard(_ parsed: ParsedWildcard) -> String {
        if parsed.excluded.isEmpty {
            return parsed.hadAnchorCaret ? "^" + parsed.body : parsed.body
        }
        let lookahead = parsed.excluded.map { $0 + "$" }.joined(separator: "|")
        let suffix = parsed.hadAnchorCaret ? parsed.body : "(?:\(parsed.body))"
        return "^(?!\(lookahead))\(suffix)"
    }

    static func excludingAccount(_ account: String, from pattern: String) -> String {
        var parsed = parseNegatedWildcard(pattern)
        if !parsed.excluded.contains(account) {
            parsed.excluded.append(account)
        }
        return rebuildWildcard(parsed)
    }

    static func includingAccountBack(_ account: String, in pattern: String) -> String {
        var parsed = parseNegatedWildcard(pattern)
        parsed.excluded.removeAll { $0 == account }
        return rebuildWildcard(parsed)
    }
}
