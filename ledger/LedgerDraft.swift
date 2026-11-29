import Foundation

struct LedgerDraftPosting: Identifiable {
    let id = UUID()
    var account: String?
    var quantity = ""
    var currency: String
    var negative = false
    var annotation = ""

    func line(decimalSeparator: String) -> String? {
        guard let account, Beancount.validAccount(account), Beancount.validCurrency(currency) else { return nil }
        let number = quantity.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: decimalSeparator, with: ".")
        let suffix = annotation.trimmingCharacters(in: .whitespaces)
        guard number.range(of: #"^(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$"#, options: .regularExpression) != nil,
              Beancount.decimal(number) != nil,
              !suffix.contains(where: \.isNewline), !suffix.contains("\0"),
              suffix.isEmpty || suffix.hasPrefix("{") || suffix.hasPrefix("@") else { return nil }
        let normalized = number.hasPrefix(".") ? "0" + number : number.hasSuffix(".") ? String(number.dropLast()) : number
        return "  \(account)  \(negative ? "-" : "")\(normalized) \(currency)" + (suffix.isEmpty ? "" : " " + suffix)
    }
}

enum LedgerDraft {
    static func initialPostings(in document: LedgerDocument, context: String?, date: Date) -> [LedgerDraftPosting] {
        let day = LedgerDates.calendar.startOfDay(for: date)
        let selected = context.flatMap { document.accounts[$0] }.flatMap { $0.isOpen(on: day) ? $0 : nil }
        let currency = selected?.currencies.first ?? document.operatingCurrencies.first ?? "CAD"
        let negative = selected.flatMap { document.category(of: $0.name)?.displaySign } == -1
        return [.init(account: selected?.name, currency: currency, negative: negative),
                .init(currency: currency, negative: !negative)]
    }

    enum Status: Equatable {
        case incomplete
        case invalid
        case unbalanced(LedgerTotals)
        case balanced
        case needsBooking

        var canSave: Bool { self == .balanced || self == .needsBooking }
    }

    static func status(_ drafts: [LedgerDraftPosting], decimalSeparator: String) -> Status {
        guard drafts.count >= 2,
              drafts.allSatisfy({ $0.account != nil && !$0.quantity.trimmingCharacters(in: .whitespaces).isEmpty }) else { return .incomplete }
        var totals = LedgerTotals()
        var needsBooking = false
        for draft in drafts {
            guard let post = parse(draft, decimalSeparator: decimalSeparator), let units = post.units else { return .invalid }
            // An explicit cost on a reduction must also match an existing lot; the write
            // path re-books even transactions with a fully known, zero residual here.
            if let cost = post.cost {
                if let rate = cost.rate(for: units) {
                    let weight = units.number * (cost.per ?? 0) + (units.number < 0 ? -1 : 1) * (cost.total ?? 0)
                    totals.add(.init(number: weight, currency: rate.currency))
                } else { needsBooking = true }
            } else {
                for weight in post.weights { totals.add(weight) }
            }
        }
        if needsBooking { return .needsBooking }
        return totals.values.isEmpty ? .balanced : .unbalanced(totals)
    }

    static func fill(_ drafts: [LedgerDraftPosting], decimalSeparator: String) -> (id: UUID, amount: Decimal)? {
        var empty: LedgerDraftPosting?
        var balance: Decimal = 0
        guard drafts.count >= 2, let currency = drafts.first?.currency else { return nil }
        for draft in drafts {
            guard draft.currency == currency, draft.account != nil, draft.annotation.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            if draft.quantity.trimmingCharacters(in: .whitespaces).isEmpty {
                guard empty == nil else { return nil }
                empty = draft
            } else {
                guard let number = parse(draft, decimalSeparator: decimalSeparator)?.units?.number else { return nil }
                balance += number
            }
        }
        guard let empty, balance != 0 else { return nil }
        return (empty.id, -balance)
    }

    private static func parse(_ posting: LedgerDraftPosting, decimalSeparator: String) -> LedgerPosting? {
        posting.line(decimalSeparator: decimalSeparator).flatMap { Beancount.parsePosting($0.trimmingCharacters(in: .whitespaces)) }
    }
}
