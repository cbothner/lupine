import Foundation

struct LedgerDraftPosting: Identifiable {
    let id = UUID()
    var account: String?
    var quantity = ""
    var currency: String
    var negative = false
    var annotation = ""

    var isAutoAmount: Bool {
        quantity.trimmingCharacters(in: .whitespaces).isEmpty
            && annotation.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func line(decimalSeparator: String) -> String? {
        guard let account, Beancount.validAccount(account) else { return nil }
        let number = quantity.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: decimalSeparator, with: ".")
        let suffix = annotation.trimmingCharacters(in: .whitespaces)
        if number.isEmpty {
            guard suffix.isEmpty else { return nil }
            return "  \(account)"
        }
        guard Beancount.validCurrency(currency),
              number.range(of: #"^(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$"#, options: .regularExpression) != nil,
              Beancount.decimal(number) != nil,
              !suffix.contains(where: \.isNewline), !suffix.contains("\0"),
              suffix.isEmpty || suffix.hasPrefix("{") || suffix.hasPrefix("@") else { return nil }
        let normalized = number.hasPrefix(".") ? "0" + number : number.hasSuffix(".") ? String(number.dropLast()) : number
        return "  \(account)  \(negative ? "-" : "")\(normalized) \(currency)" + (suffix.isEmpty ? "" : " " + suffix)
    }
}

enum LedgerDraft {
    private static let tagBodyPattern = try! NSRegularExpression(pattern: #"^[A-Za-z0-9\-_/.]+$"#)

    static func initialPostings(in document: LedgerDocument, context: String?, date: Date) -> [LedgerDraftPosting] {
        let day = LedgerDates.calendar.startOfDay(for: date)
        let selected = context.flatMap { document.accounts[$0] }.flatMap { $0.isOpen(on: day) ? $0 : nil }
        let preferred = document.operatingCurrencies.first ?? "CAD"
        let currency = inferredCurrency(for: selected, in: document, preferred: preferred) ?? preferred
        let negative = selected.flatMap { document.category(of: $0.name)?.displaySign } == -1
        return [.init(account: selected?.name, currency: currency, negative: negative),
                .init(currency: currency, negative: !negative)]
    }

    private static func inferredCurrency(for account: LedgerAccount?, in document: LedgerDocument, preferred: String) -> String? {
        guard let account else { return nil }
        if !account.currencies.isEmpty {
            return account.currencies.sorted { LedgerFormat.compareCurrencies($0, $1, preferred: preferred) }.first
        }
        var found: String?
        for transaction in document.transactions {
            for posting in transaction.postings where posting.account == account.name {
                guard let code = posting.units?.currency else { continue }
                if let existing = found {
                    if existing != code { return nil }
                } else {
                    found = code
                }
            }
        }
        return found
    }

    struct Duplicate {
        let date: Date
        let flag: String
        let payee: String
        let memo: String
        let tags: [String]
        let postings: [LedgerDraftPosting]
        let file: String
    }

    static func duplicate(of transaction: LedgerTransaction, in document: LedgerDocument,
                          today: Date, decimalSeparator: String) -> Duplicate {
        let day = LedgerDates.calendar.startOfDay(for: today)
        let mapped = postings(from: transaction, in: document, decimalSeparator: decimalSeparator, fallbackDate: day)
        return Duplicate(
            date: day,
            flag: "*",
            payee: transaction.payee,
            memo: transaction.narration,
            tags: transaction.tags,
            postings: mapped,
            file: document.root
        )
    }

    static func postings(from transaction: LedgerTransaction, in document: LedgerDocument,
                         decimalSeparator: String, fallbackDate: Date? = nil) -> [LedgerDraftPosting] {
        let fallbackCurrency = document.operatingCurrencies.first ?? "CAD"
        let mapped = transaction.postings.map { posting -> LedgerDraftPosting in
            let units = posting.units
            let currency = units?.currency ?? posting.currencyHint
                ?? document.accounts[posting.account]?.currencies.first ?? fallbackCurrency
            let negative = (units?.number ?? 0) < 0
            let quantity = units.map { formatQuantity(abs($0.number), places: posting.unitPlaces, decimalSeparator: decimalSeparator) } ?? ""
            return LedgerDraftPosting(
                account: posting.account,
                quantity: quantity,
                currency: currency,
                negative: negative,
                annotation: posting.annotation
            )
        }
        if mapped.count >= 2 { return mapped }
        if mapped.count == 1 {
            return mapped + [.init(currency: mapped[0].currency, negative: !mapped[0].negative)]
        }
        return initialPostings(in: document, context: nil, date: fallbackDate ?? transaction.date)
    }

    static func formatQuantity(_ value: Decimal, places: Int?, decimalSeparator: String) -> String {
        let naturalPlaces = max(0, -value.exponent)
        let minPlaces = places ?? naturalPlaces
        let maxPlaces = max(minPlaces, naturalPlaces)
        let style = Decimal.FormatStyle.number
            .grouping(.never)
            .precision(.fractionLength(minPlaces...maxPlaces))
            .locale(Locale(identifier: "en_US_POSIX"))
        return value.formatted(style).replacingOccurrences(of: ".", with: decimalSeparator)
    }

    static func normalizeTag(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let prefix: String
        let body: String
        if trimmed.hasPrefix("#") || trimmed.hasPrefix("^") {
            prefix = String(trimmed.prefix(1))
            body = String(trimmed.dropFirst())
        } else {
            prefix = "#"
            body = trimmed
        }
        guard !body.isEmpty,
              tagBodyPattern.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) != nil else {
            return nil
        }
        return prefix + body
    }

    static func metadataLines(from source: LedgerSource?) -> [String] {
        guard let source else { return [] }
        let lines = source.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count > 1 else { return [] }
        var result: [String] = []
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(";") { continue }
            guard let key = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).first,
                  key.last == ":", key.first?.isLowercase == true else { break }
            result.append(line)
        }
        return result
    }

    static func formatTransaction(date: Date, flag: String = "*", payee: String, memo: String,
                                  tags: [String], postings: [LedgerDraftPosting],
                                  metadataLines: [String] = [], decimalSeparator: String) -> String? {
        guard postings.filter(\.isAutoAmount).count <= 1 else { return nil }
        let lines = postings.compactMap { $0.line(decimalSeparator: decimalSeparator) }
        guard lines.count == postings.count, lines.count >= 2 else { return nil }
        let party = payee.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = party.isEmpty ? Beancount.quote(notes) : Beancount.quote(party) + " " + Beancount.quote(notes)
        var seenTags: Set<String> = []
        var normalizedTags: [String] = []
        for tag in tags {
            guard let normalized = normalizeTag(tag) else { return nil }
            if seenTags.insert(normalized).inserted { normalizedTags.append(normalized) }
        }
        let tagSuffix = normalizedTags.isEmpty ? "" : " " + normalizedTags.joined(separator: " ")
        let header = "\(LedgerDates.iso(date)) \(flag) \(heading)\(tagSuffix)"
        return ([header] + metadataLines + lines).joined(separator: "\n")
    }

    static func initialBalanceAccount(in document: LedgerDocument, context: String?, date: Date) -> (account: String?, currency: String) {
        let day = LedgerDates.calendar.startOfDay(for: date)
        let selected = context.flatMap { document.accounts[$0] }.flatMap { $0.isOpen(on: day) ? $0 : nil }
        let preferred = document.operatingCurrencies.first ?? "CAD"
        let currency = inferredCurrency(for: selected, in: document, preferred: preferred) ?? preferred
        return (selected?.name, currency)
    }

    static func ledgerBalance(for account: String, currency: String, before date: Date, in document: LedgerDocument) -> Decimal {
        let day = LedgerDates.calendar.startOfDay(for: date)
        var total = Decimal.zero
        for tx in document.transactions {
            if tx.date >= day { break }
            for posting in tx.postings where LedgerDocument.contains(posting.account, in: account) {
                if let units = posting.units, units.currency == currency {
                    total += units.number
                }
            }
        }
        return total
    }

    static func parseNormalizedDecimal(_ raw: String, decimalSeparator: String) -> (normalized: String, value: Decimal, places: Int)? {
        let number = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: decimalSeparator, with: ".")
        guard number.range(of: #"^(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$"#, options: .regularExpression) != nil,
              let value = Beancount.decimal(number) else { return nil }
        let normalized = number.hasPrefix(".") ? "0" + number : number.hasSuffix(".") ? String(number.dropLast()) : number
        let places = normalized.firstIndex(of: ".").map { normalized.distance(from: normalized.index(after: $0), to: normalized.endIndex) } ?? 0
        return (normalized, value, places)
    }

    static func formatBalanceAssertion(date: Date, account: String?, quantity: String, negative: Bool,
                                       currency: String, tolerance: String = "", decimalSeparator: String) -> String? {
        guard let account, Beancount.validAccount(account), Beancount.validCurrency(currency),
              let parsed = parseNormalizedDecimal(quantity, decimalSeparator: decimalSeparator) else { return nil }
        let sign = negative && parsed.value != 0 ? "-" : ""
        let trimmedTolerance = tolerance.trimmingCharacters(in: .whitespaces)
        let amountPart: String
        if trimmedTolerance.isEmpty {
            amountPart = "\(sign)\(parsed.normalized) \(currency)"
        } else {
            guard let parsedTol = parseNormalizedDecimal(trimmedTolerance, decimalSeparator: decimalSeparator),
                  parsedTol.value >= 0 else { return nil }
            amountPart = "\(sign)\(parsed.normalized) ~ \(parsedTol.normalized) \(currency)"
        }
        return "\(LedgerDates.iso(date)) balance \(account)  \(amountPart)"
    }

    enum Status: Equatable {
        case incomplete
        case invalid
        case unbalanced(LedgerTotals)
        case balanced
        case autoBalanced
        case needsBooking

        var canSave: Bool { self == .balanced || self == .autoBalanced || self == .needsBooking }
    }

    static func status(_ drafts: [LedgerDraftPosting], decimalSeparator: String,
                       booking: LedgerBookingOptions? = nil) -> Status {
        guard drafts.count >= 2, drafts.allSatisfy({ $0.account != nil }) else { return .incomplete }
        let blankPostings = drafts.filter { $0.quantity.trimmingCharacters(in: .whitespaces).isEmpty }
        if blankPostings.count > 1 { return .incomplete }
        if blankPostings.count == 1 {
            guard blankPostings[0].isAutoAmount else { return .invalid }
            for draft in drafts where !draft.isAutoAmount {
                guard let post = parse(draft, decimalSeparator: decimalSeparator), post.units != nil else { return .invalid }
            }
            return .autoBalanced
        }
        var totals = LedgerTotals()
        var magnitude: [String: Decimal] = [:]
        var parsed: [LedgerPosting] = []
        var needsBooking = false
        for draft in drafts {
            guard let post = parse(draft, decimalSeparator: decimalSeparator), let units = post.units else { return .invalid }
            parsed.append(post)
            // An explicit cost on a reduction must also match an existing lot; the write
            // path re-books even transactions with a fully known, zero residual here.
            if let cost = post.cost {
                if let rate = cost.rate(for: units) {
                    let weight = units.number * (cost.per ?? 0) + (units.number < 0 ? -1 : 1) * (cost.total ?? 0)
                    let amount = LedgerAmount(number: weight, currency: rate.currency)
                    totals.add(amount)
                    magnitude[amount.currency] = max(magnitude[amount.currency, default: 0], abs(amount.number))
                } else { needsBooking = true }
            } else {
                for weight in post.weights {
                    totals.add(weight)
                    magnitude[weight.currency] = max(magnitude[weight.currency, default: 0], abs(weight.number))
                }
            }
        }
        if needsBooking { return .needsBooking }
        if totals.values.isEmpty { return .balanced }
        if let booking {
            let tolerances = inferredTolerances(for: parsed, options: booking)
            let fallback = booking.tolerance["*"] ?? 0
            var residual = LedgerTotals()
            for amount in totals.amounts(preferred: nil) {
                let epsilon = magnitude[amount.currency, default: 0] * Decimal(sign: .plus, exponent: -27, significand: 1)
                if abs(amount.number) > max(tolerances[amount.currency] ?? fallback, epsilon) {
                    residual.add(amount)
                }
            }
            return residual.values.isEmpty ? .balanced : .unbalanced(residual)
        }
        return .unbalanced(totals)
    }

    private static func inferredTolerances(for postings: [LedgerPosting], options: LedgerBookingOptions) -> [String: Decimal] {
        var result = options.tolerance
        var byCost: [String: Decimal] = [:]
        for posting in postings {
            guard let code = posting.units?.currency, let places = posting.unitPlaces, places > 0 else { continue }
            let tolerance = Decimal(sign: .plus, exponent: -places, significand: 1) * options.toleranceMultiplier
            result[code] = max(result[code, default: 0], tolerance)
            if options.inferToleranceFromCost {
                if let cost = posting.cost, let code = cost.currency {
                    let limit = [cost.per, cost.total].compactMap { $0 }.map { $0 * tolerance }.min() ?? Decimal(0.5)
                    byCost[code, default: 0] += min(limit, Decimal(0.5))
                }
                if let price = posting.unitPrice { byCost[price.currency, default: 0] += min(Decimal(0.5), tolerance * price.number) }
            }
        }
        for (code, tolerance) in byCost { result[code] = max(result[code, default: 0], tolerance) }
        return result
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
