import Foundation

struct LedgerParseResult {
    var document = LedgerDocument()
    var includes: [(path: String, line: Int)] = []
    var checks: [LedgerCheck] = []
    var booking: String { document.booking.method }
}

struct LedgerCheck: Sendable {
    enum Kind: Sendable {
        case pad(source: String)
        case balance(LedgerAmount, tolerance: Decimal?, places: Int)
    }

    var date: Date
    var account: String
    var kind: Kind
    var path: String
    var line: Int
}

enum Beancount {
    private struct Line {
        let text: String
        let bytes: Range<Int>
        var indented: Bool { text.first?.isWhitespace == true }
    }

    private static let stringPattern = try! NSRegularExpression(pattern: #"^"(?:[^"\\]|\\.)*""#)
    private static let accountPattern = try! NSRegularExpression(pattern: #"^\p{Lu}[\p{L}\p{N}-]*(?::[\p{Lu}\p{N}][\p{L}\p{N}-]*)+$"#)
    private static let datePattern = try! NSRegularExpression(pattern: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#)
    private static let currencyPattern = try! NSRegularExpression(pattern: #"^[A-Z](?:[A-Z0-9'._-]*[A-Z0-9])?$"#)
    private static let numberToken = try! NSRegularExpression(pattern: #"^(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]*)?|^\.[0-9]+"#)
    private static let flags: Set<String> = ["*", "!", "&", "?", "%", "P", "S", "T", "C", "U", "R", "M", "X"]

    static func validAccount(_ text: String) -> Bool { matches(accountPattern, text) }
    static func validCurrency(_ text: String) -> Bool { matches(currencyPattern, text) }

    static func quote(_ text: String) -> String {
        let singleLine = text.components(separatedBy: .newlines).joined(separator: " ")
        return "\"" + singleLine.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func parse(_ data: Data, path: String) -> LedgerParseResult {
        var result = LedgerParseResult()
        let lines = sourceLines(data)
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let text = clean(line.text)
            let lineNumber = index + 1
            index += 1
            if text.isEmpty || line.indented { continue }
            let words = text.split(maxSplits: 2, whereSeparator: \.isWhitespace).map(String.init)
            switch words.first {
            case "include":
                if let rest = text.dropFirst("include".count).trimmingCharacters(in: .whitespaces).nonempty,
                   let token = takeString(rest), token.rest.isEmpty {
                    result.includes.append((token.value, lineNumber))
                } else {
                    warn(&result, path, lineNumber, "Invalid include.")
                }
                continue
            case "option":
                if let key = takeString(text.dropFirst("option".count).trimmingCharacters(in: .whitespaces)),
                   let value = takeString(key.rest), value.rest.isEmpty {
                    applyOption(key.value, value.value, to: &result.document)
                }
                continue
            case "plugin":
                if let plugin = takeString(trim(String(text.dropFirst("plugin".count)))) {
                    switch plugin.value {
                    case "beancount.plugins.implicit_prices": result.document.booking.implicitPrices = true
                    case "plugins.auto_open_subaccounts":
                        let config = takeString(plugin.rest)?.value ?? ""
                        result.document.booking.autoOpenParents.formUnion(config.split { $0.isWhitespace || ",[](){}\"'".contains($0) }
                            .map(String.init).filter(validAccount))
                    default: warn(&result, path, lineNumber, "Plugin not supported on iPhone: \(plugin.value).")
                    }
                }
                continue
            default: break
            }
            guard let first = words.first, matches(datePattern, first) else { continue }
            guard let date = LedgerDates.parse(first), words.count >= 2 else {
                warn(&result, path, lineNumber, "Invalid dated directive.")
                continue
            }
            let flag = words[1]
            let body = words.count == 3 ? words[2] : ""
            if flag == "txn" || flags.contains(flag) {
                var end = index
                // Blank lines between postings are tolerated; do not claim trailing separators.
                while index < lines.count {
                    if lines[index].indented { end = index + 1 }
                    else if !clean(lines[index].text).isEmpty || !lines[index].text.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    index += 1
                }
                let range = line.bytes.lowerBound ..< lines[end - 1].bytes.upperBound
                let source = LedgerSource(path: path, line: lineNumber, bytes: range, original: data.subdata(in: range))
                guard let header = transactionHeader(body) else {
                    warn(&result, path, lineNumber, "Invalid transaction header.")
                    continue
                }
                var postings: [LedgerPosting] = []
                var txMeta: [String: String] = [:]
                var valid = true
                for pos in lineNumber ..< end {
                    let text = clean(lines[pos].text)
                    if text.isEmpty { continue }
                    if isMetadata(text) {
                        if let colon = text.firstIndex(of: ":") {
                            let key = String(text[..<colon])
                            let rawVal = trim(String(text[text.index(after: colon)...]))
                            let val = takeString(rawVal)?.value ?? rawVal
                            if postings.isEmpty {
                                txMeta[key] = val
                            } else {
                                postings[postings.count - 1].meta[key] = val
                            }
                        }
                        continue
                    }
                    if let posting = parsePosting(text) {
                        postings.append(posting)
                        if result.document.accounts[posting.account] == nil {
                            result.document.accounts[posting.account] = LedgerAccount(name: posting.account)
                        }
                    } else {
                        warn(&result, path, pos + 1, "Unrecognized posting; transaction omitted.")
                        valid = false
                    }
                }
                if valid {
                    result.document.datedEntries.insert(date)
                    result.document.transactions.append(.init(id: "\(path):\(lineNumber)", date: date,
                        flag: flag == "txn" ? "*" : flag, payee: header.payee, narration: header.narration,
                        tags: header.tags, postings: postings, meta: txMeta, source: source))
                }
                continue
            }
            let fields = body.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
            guard let name = fields.first else {
                warn(&result, path, lineNumber, "Missing \(flag) details.")
                continue
            }
            let rest = fields.count > 1 ? fields[1] : ""
            switch flag {
            case "open", "close":
                guard validAccount(name) else { warn(&result, path, lineNumber, "Invalid account."); continue }
                result.document.datedEntries.insert(date)
                var account = result.document.accounts[name] ?? LedgerAccount(name: name)
                if flag == "open" {
                    account.opened = date
                    let split = rest.split(separator: "\"", maxSplits: 1, omittingEmptySubsequences: false)
                    account.currencies = split.first?.split(separator: ",").map { trim(String($0)) }.filter(validCurrency) ?? []
                    account.booking = rest.firstIndex(of: "\"").flatMap { takeString(String(rest[$0...]))?.value }
                    let metadata = followingMetadata(lines, after: index)
                    if let value = metadata["fava-collapse"] ?? metadata["fava-collapse-account"], let flag = bool(value) {
                        result.document.presentation.collapseMetadata[name] = flag
                    }
                } else { account.closed = date }
                result.document.accounts[name] = account
            case "price":
                if validCurrency(name), let quote = money(rest), quote.number >= 0 {
                    result.document.datedEntries.insert(date)
                    result.document.prices.append(.init(date: date, currency: name, quote: quote))
                    if !result.document.priceFiles.contains(path) { result.document.priceFiles.append(path) }
                } else { warn(&result, path, lineNumber, "Invalid price.") }
            case "pad":
                if validAccount(name), validAccount(rest) {
                    result.document.datedEntries.insert(date)
                    result.checks.append(.init(date: date, account: name, kind: .pad(source: rest), path: path, line: lineNumber))
                    for account in [name, rest] where result.document.accounts[account] == nil {
                        result.document.accounts[account] = LedgerAccount(name: account)
                    }
                } else { warn(&result, path, lineNumber, "Invalid pad.") }
            case "balance":
                let parts = rest.split(separator: "~", maxSplits: 1, omittingEmptySubsequences: false).map { trim(String($0)) }
                if validAccount(name), parts.count == 2, let tolerance = money(parts[1]), let number = decimal(parts[0]), tolerance.number >= 0 {
                    result.document.datedEntries.insert(date)
                    result.checks.append(.init(date: date, account: name, kind: .balance(.init(number: number, currency: tolerance.currency), tolerance: tolerance.number, places: 0), path: path, line: lineNumber))
                } else if validAccount(name), let (amount, places) = measuredMoney(rest) {
                    result.document.datedEntries.insert(date)
                    result.checks.append(.init(date: date, account: name, kind: .balance(amount, tolerance: nil, places: places), path: path, line: lineNumber))
                } else { warn(&result, path, lineNumber, "Invalid balance assertion.") }
            case "custom":
                var end = index
                var scan = index
                while scan < lines.count, lines[scan].indented {
                    if !clean(lines[scan].text).isEmpty { end = scan + 1 }
                    scan += 1
                }
                let range = line.bytes.lowerBound ..< lines[end - 1].bytes.upperBound
                let source = LedgerSource(path: path, line: lineNumber, bytes: range, original: data.subdata(in: range))
                let directiveName = takeString(body)?.value
                if directiveName != "fava-option" && directiveName != "fava-extension" {
                    result.document.datedEntries.insert(date)
                }
                if let message = applyCustom(body, date: date, metadata: followingMetadata(lines, after: index),
                                             source: source, to: &result.document) {
                    warn(&result, path, lineNumber, message)
                }
                index = scan
            case "commodity":
                if validCurrency(name) {
                    result.document.datedEntries.insert(date)
                    let metadata = followingMetadata(lines, after: index)
                    if let raw = metadata["price"], let spec = takeString(raw)?.value {
                        let sources = parsePriceSources(spec)
                        if !sources.isEmpty { result.document.commodityPrices[name] = sources }
                    }
                }
            case "note":
                result.document.datedEntries.insert(date)
                if validAccount(name), let comment = takeString(rest) {
                    result.document.notes.append(.init(date: date, account: name, comment: comment.value, path: path, line: lineNumber))
                }
            case "event", "document", "query":
                result.document.datedEntries.insert(date)
            default: warn(&result, path, lineNumber, "Unsupported directive: \(flag).")
            }
        }
        return result
    }

    private static func sourceLines(_ data: Data) -> [Line] {
        let bom = data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        return data.withUnsafeBytes { raw -> [Line] in
            let bytes = raw.bindMemory(to: UInt8.self)
            var lines: [Line] = []
            var start = bom
            for index in bom..<bytes.count where bytes[index] == 10 {
                let end = index > start && bytes[index - 1] == 13 ? index - 1 : index
                lines.append(.init(text: String(decoding: bytes[start..<end], as: UTF8.self), bytes: start ..< index + 1))
                start = index + 1
            }
            if start < bytes.count {
                lines.append(.init(text: String(decoding: bytes[start...], as: UTF8.self), bytes: start ..< bytes.count))
            }
            return lines
        }
    }

    private static func transactionHeader(_ text: String) -> (payee: String, narration: String, tags: [String])? {
        var rest = text
        var strings: [String] = []
        while let token = takeString(rest) {
            strings.append(token.value)
            rest = token.rest
        }
        let tags = rest.split(whereSeparator: \.isWhitespace).map(String.init)
        guard strings.count <= 2, tags.allSatisfy({ $0.count > 1 && ($0.hasPrefix("#") || $0.hasPrefix("^")) }) else { return nil }
        return (strings.count == 2 ? strings[0] : "", strings.last ?? "", tags)
    }

    static func parsePosting(_ text: String) -> LedgerPosting? {
        var parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        if let first = parts.first, flags.contains(first), parts.count == 2 {
            parts = parts[1].split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        }
        guard let account = parts.first, validAccount(account) else { return nil }
        var posting = LedgerPosting(account: account)
        guard parts.count == 2 else { return posting }
        let rest = parts[1]
        let annotationStart = rest.firstIndex(where: { $0 == "{" || $0 == "@" }) ?? rest.endIndex
        let amount = trim(String(rest[..<annotationStart]))
        var annotation = String(rest[annotationStart...])
        posting.annotation = annotation
        if let (units, places) = measuredMoney(amount) { posting.units = units; posting.unitPlaces = places }
        else if validCurrency(amount) { posting.currencyHint = amount }
        else { return nil }
        if posting.units == nil && !annotation.isEmpty { return nil }
        if annotation.hasPrefix("{") {
            let total = annotation.hasPrefix("{{")
            guard let end = outsideQuotes(annotation, delimiter: "}") else { return nil }
            let body = annotation[annotation.startIndex..<end].dropFirst(total ? 2 : 1)
            let remainder = annotation[end...]
            guard !total || remainder.hasPrefix("}}"), let cost = parseCost(trim(String(body)), total: total) else { return nil }
            posting.cost = cost
            annotation = trim(String(remainder.dropFirst(total ? 2 : 1)))
        }
        if annotation.hasPrefix("@") {
            let total = annotation.hasPrefix("@@")
            guard let price = money(trim(String(annotation.dropFirst(total ? 2 : 1)))), price.number >= 0 else { return nil }
            posting.price = price
            posting.totalPrice = total
        } else if !annotation.isEmpty { return nil }
        return posting
    }

    private static func parseCost(_ text: String, total: Bool) -> LedgerCostSpec? {
        var cost = LedgerCostSpec()
        var rest = text
        while !rest.isEmpty {
            // A comma between digits is part of a grouped number, not a cost separator.
            let end = outsideQuotes(rest, delimiter: ",", ignoreNumericComma: true) ?? rest.endIndex
            let piece = trim(String(rest[..<end]))
            rest = end == rest.endIndex ? "" : trim(String(rest[rest.index(after: end)...]))
            if piece == "*" { cost.merge = true }
            else if let date = LedgerDates.parse(piece), cost.date == nil { cost.date = date }
            else if let label = takeString(piece), label.rest.isEmpty, cost.label == nil { cost.label = label.value }
            else if validCurrency(piece), cost.currency == nil { cost.currency = piece }
            else if cost.currency == nil {
                if let hash = piece.firstIndex(of: "#"), !total,
                   let subtotal = money(trim(String(piece[piece.index(after: hash)...]))) {
                    let per = trim(String(piece[..<hash]))
                    guard per.isEmpty || decimal(per) != nil else { return nil }
                    cost.per = decimal(per)
                    cost.total = subtotal.number
                    cost.currency = subtotal.currency
                } else if let amount = money(piece) {
                    cost.per = total ? nil : amount.number
                    cost.total = total ? amount.number : nil
                    cost.currency = amount.currency
                } else { return nil }
            } else { return nil }
        }
        return cost
    }

    private static func money(_ text: String) -> LedgerAmount? { measuredMoney(text)?.0 }

    private static func measuredMoney(_ text: String) -> (LedgerAmount, Int)? {
        guard let split = text.lastIndex(where: \.isWhitespace) else { return nil }
        let currency = String(text[text.index(after: split)...])
        guard validCurrency(currency), let value = measuredDecimal(trim(String(text[..<split]))) else { return nil }
        return (.init(number: value.number, currency: currency), value.places)
    }

    static func decimal(_ text: String) -> Decimal? { measuredDecimal(text)?.number }

    private struct MeasuredDecimal {
        var number: Decimal
        var places: Int
    }

    private static func measuredDecimal(_ text: String) -> MeasuredDecimal? {
        var expression = Expression(rest: text)
        guard let value = expression.sum(), !value.number.isNaN, trim(expression.rest).isEmpty else { return nil }
        return value
    }

    private struct Expression {
        var rest: String
        var depth = 0

        mutating func sum() -> MeasuredDecimal? {
            guard var value = product() else { return nil }
            while let op = take("+-") {
                guard let next = product() else { return nil }
                value.number = op == "+" ? value.number + next.number : value.number - next.number
                value.places = max(value.places, next.places)
            }
            return value
        }

        mutating func product() -> MeasuredDecimal? {
            guard var value = atom() else { return nil }
            while let op = take("*/") {
                guard let next = atom(), op != "/" || next.number != 0 else { return nil }
                if op == "*" {
                    value.number *= next.number
                    value.places = min(38, value.places + next.places)
                } else {
                    value.number /= next.number
                    value.places = max(0, -value.number.exponent, value.places - next.places)
                }
            }
            return value
        }

        mutating func atom() -> MeasuredDecimal? {
            guard depth < 48 else { return nil }
            depth += 1
            defer { depth -= 1 }
            if let sign = take("+-") {
                guard var value = atom() else { return nil }
                if sign == "-" { value.number = -value.number }
                return value
            }
            if take("(") != nil {
                guard let value = sum(), take(")") != nil else { return nil }
                return value
            }
            guard let range = matchRange(numberToken, rest) else { return nil }
            let token = rest[range].replacingOccurrences(of: ",", with: "")
            rest.removeSubrange(range)
            guard let number = Decimal(string: token, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
            return .init(number: number, places: token.firstIndex(of: ".").map { token.distance(from: $0, to: token.endIndex) - 1 } ?? 0)
        }

        mutating func take(_ chars: String) -> Character? {
            rest = String(rest.drop(while: \.isWhitespace))
            guard let first = rest.first, chars.contains(first) else { return nil }
            rest.removeFirst()
            return first
        }
    }

    private static func applyOption(_ key: String, _ value: String, to document: inout LedgerDocument) {
        switch key {
        case "operating_currency":
            if validCurrency(value) { document.operatingCurrencies.append(value) }
        case "booking_method": document.booking.method = value
        case "account_rounding":
            let account = value.contains(":") ? value : document.root(for: .equity) + ":" + value
            if validAccount(account) { document.booking.rounding = account }
        case "tolerance_multiplier", "inferred_tolerance_multiplier":
            if let number = decimal(value), number >= 0 { document.booking.toleranceMultiplier = number }
        case "infer_tolerance_from_cost": document.booking.inferToleranceFromCost = bool(value) ?? false
        case "display_precision", "inferred_tolerance_default":
            let fields = value.split(separator: ":", maxSplits: 1).map(String.init)
            if fields.count == 2, validCurrency(fields[0]) || fields[0] == "*", let precision = measuredDecimal(fields[1]), precision.number >= 0 {
                if key == "display_precision" { document.presentation.format.places[fields[0]] = min(precision.places, 38) }
                else { document.booking.tolerance[fields[0]] = precision.number }
            }
        default:
            if let category = LedgerCategory.allCases.first(where: { "name_" + $0.rawValue.lowercased() == key }) {
                document.roots[category] = value
            }
        }
    }

    private static func applyCustom(_ body: String, date: Date, metadata: [String: String], source: LedgerSource,
                                    to document: inout LedgerDocument) -> String? {
        guard let directive = takeString(body) else { return nil }
        switch directive.value {
        case "fava-option":
            guard let key = takeString(directive.rest), let value = takeString(key.rest) else { return nil }
            switch key.value.replacingOccurrences(of: "_", with: "-") {
            case "collapse-pattern": document.presentation.collapsePatterns.append(value.value)
            case "show-closed-accounts": document.presentation.showClosed = bool(value.value) ?? false
            case "locale": document.presentation.format.localeIdentifier = value.value
            case "import-config":
                let trimmed = value.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { document.importSettings.importConfig = trimmed }
            case "import-dirs":
                for dir in value.value.split(separator: ":").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !dir.isEmpty {
                    if !document.importSettings.importDirs.contains(dir) {
                        document.importSettings.importDirs.append(dir)
                    }
                }
            default: break
            }
        case "fava-extension":
            if let ext = takeString(directive.rest), ext.value == "fava_envelope" {
                document.budget.enabled = true
                document.budget.extensionDate = LedgerYearMonth(date)
            }
        case "envelope":
            return applyEnvelope(directive.rest, date: date, metadata: metadata, source: source, to: &document)
        case "acb-account":
            guard let account = takeString(directive.rest), validAccount(account.value), account.rest.isEmpty else {
                return "Invalid ACB directive."
            }
            document.acb.accountRoots.insert(account.value)
        case "acb-residency":
            document.acb.residencyDates.insert(date)
        case "acb-opening-value", "acb-opening-fmv":
            var account: String?
            var fields = directive.rest
            if directive.value == "acb-opening-value" {
                guard let value = takeString(fields), validAccount(value.value) else { return "Invalid ACB directive." }
                account = value.value
                fields = value.rest
            }
            guard let commodity = takeString(fields), validCurrency(commodity.value), let value = money(commodity.rest), value.number >= 0,
                  account != nil || value.number > 0 else { return "Invalid ACB directive." }
            document.acb.openingValues.append(.init(date: date, account: account, commodity: commodity.value, value: value,
                                                    observedQuantity: metadata["observed-quantity"].flatMap(decimal)))
        default: break
        }
        return nil
    }

    private static func applyEnvelope(_ rest: String, date: Date, metadata: [String: String], source: LedgerSource,
                                      to document: inout LedgerDocument) -> String? {
        guard let command = takeString(rest) else { return "Invalid envelope directive." }
        document.budget.enabled = true
        if !document.budget.files.contains(source.path) { document.budget.files.append(source.path) }
        let month = LedgerYearMonth(date)
        switch command.value {
        case "start date":
            guard let value = takeString(command.rest), value.rest.isEmpty, let start = LedgerYearMonth.parse(value.value) else {
                return "Invalid envelope start date."
            }
            document.budget.startDate = start
        case "months ahead":
            let raw = takeString(command.rest).flatMap { $0.rest.isEmpty ? $0.value : nil } ?? command.rest
            guard let count = Int(raw), count >= 0 else { return "Invalid envelope months ahead." }
            document.budget.monthsAhead = count
        case "budget account":
            guard let pattern = takeString(command.rest), pattern.rest.isEmpty, validRegex(pattern.value) else {
                return "Invalid envelope budget account pattern."
            }
            document.budget.budgetAccounts.append(pattern.value)
        case "ignore":
            guard let pattern = takeString(command.rest), pattern.rest.isEmpty, validRegex(pattern.value) else {
                return "Invalid envelope ignore pattern."
            }
            document.budget.ignoreAccounts.append(pattern.value)
        case "income account":
            guard let pattern = takeString(command.rest), pattern.rest.isEmpty, validRegex(pattern.value) else {
                return "Invalid envelope income account pattern."
            }
            document.budget.incomeAccounts.append(pattern.value)
        case "mapping":
            guard let pattern = takeString(command.rest), validRegex(pattern.value),
                  let account = takeAccount(pattern.rest), account.rest.isEmpty else {
                return "Invalid envelope mapping."
            }
            document.budget.mappings.append(.init(pattern: pattern.value, account: account.value))
        case "currency":
            guard let code = takeString(command.rest), code.rest.isEmpty, validCurrency(code.value) else {
                return "Invalid envelope currency."
            }
            if !document.budget.currencies.contains(code.value) { document.budget.currencies.append(code.value) }
        case "allow negative rollover":
            guard let flag = bool(command.rest) else { return "Invalid envelope allow negative rollover." }
            document.budget.allowNegativeRollover = flag
        case "negative rollover":
            if let value = takeString(command.rest), value.rest.isEmpty, value.value == "allow" {
                document.budget.allowNegativeRollover = true
            }
        case "include starting balance":
            guard let flag = bool(command.rest) else { return "Invalid envelope include starting balance." }
            document.budget.includeStartingBalance = flag
        case "allocate":
            guard let account = takeAccount(command.rest), let amount = money(account.rest) else {
                return "Invalid envelope allocation."
            }
            guard let repeatUntil = parseRepeatUntil(metadata) else { return "Invalid repeat-until metadata." }
            document.budget.directives.append(.init(date: date, month: month, kind: .allocate(account: account.value, amount: amount),
                                                    repeatUntil: repeatUntil.value, source: source))
        case "allocate fill":
            guard let pattern = takeString(command.rest), pattern.rest.isEmpty, validRegex(pattern.value) else {
                return "Invalid envelope allocate fill."
            }
            guard let repeatUntil = parseRepeatUntil(metadata) else { return "Invalid repeat-until metadata." }
            document.budget.directives.append(.init(date: date, month: month, kind: .allocateFill(pattern: pattern.value),
                                                    repeatUntil: repeatUntil.value, source: source))
        case "income override":
            guard let amount = money(command.rest) else { return "Invalid envelope income override." }
            guard let repeatUntil = parseRepeatUntil(metadata) else { return "Invalid repeat-until metadata." }
            document.budget.directives.append(.init(date: date, month: month, kind: .incomeOverride(amount: amount),
                                                    repeatUntil: repeatUntil.value, source: source))
        default: break
        }
        return nil
    }

    private static func takeAccount(_ text: String) -> (value: String, rest: String)? {
        if let quoted = takeString(text) {
            return validAccount(quoted.value) ? quoted : nil
        }
        let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard let account = parts.first, validAccount(account) else { return nil }
        return (account, parts.count == 2 ? trim(parts[1]) : "")
    }

    private static func parseRepeatUntil(_ metadata: [String: String]) -> (value: LedgerBudgetRepeatEnd?, ok: Bool)? {
        guard let raw = metadata["repeat-until"] else { return (nil, true) }
        guard let token = takeString(raw), token.rest.isEmpty else { return nil }
        if token.value == "forever" { return (.forever, true) }
        guard let month = LedgerYearMonth.parse(token.value) else { return nil }
        return (.month(month), true)
    }

    private static func validRegex(_ pattern: String) -> Bool {
        (try? NSRegularExpression(pattern: "\\A(?:" + pattern + ")")) != nil
    }

    private static func followingMetadata(_ lines: [Line], after index: Int) -> [String: String] {
        var output: [String: String] = [:]
        for line in lines[index...] {
            guard line.indented else { break }
            let entry = clean(line.text)
            if isMetadata(entry), let colon = entry.firstIndex(of: ":") {
                output[String(entry[..<colon])] = trim(String(entry[entry.index(after: colon)...]))
            }
        }
        return output
    }

    static func parsePriceSources(_ text: String) -> [LedgerPriceSource] {
        var result: [LedgerPriceSource] = []
        for entry in text.split(whereSeparator: \.isWhitespace) {
            guard let colon = entry.firstIndex(of: ":") else { continue }
            let quote = String(entry[..<colon])
            let sourceList = entry[entry.index(after: colon)...]
            guard validCurrency(quote), !sourceList.isEmpty else { continue }
            for rawSource in sourceList.split(separator: ",") {
                var token = rawSource[...]
                let invert = token.first == "^"
                if invert { token = token.dropFirst() }
                guard let slash = token.firstIndex(of: "/") else { continue }
                let module = String(token[..<slash])
                let ticker = String(token[token.index(after: slash)...])
                guard !module.isEmpty, !ticker.isEmpty else { continue }
                let provider = (module.split(separator: ".").last.map(String.init) ?? module).lowercased()
                result.append(.init(quoteCurrency: quote, provider: provider, ticker: ticker, invert: invert))
            }
        }
        return result
    }

    private static func bool(_ text: String) -> Bool? {
        switch text.lowercased() { case "true", "yes", "1": true; case "false", "no", "0": false; default: nil }
    }

    private static func clean(_ text: String) -> String {
        trim(outsideQuotes(text, delimiter: ";").map { String(text[..<$0]) } ?? text)
    }

    private static func outsideQuotes(_ text: String, delimiter: Character, ignoreNumericComma: Bool = false) -> String.Index? {
        var quoted = false
        var escaped = false
        for i in text.indices {
            let char = text[i]
            if escaped { escaped = false; continue }
            if quoted && char == "\\" { escaped = true; continue }
            if char == "\"" { quoted.toggle() }
            if !quoted && char == delimiter {
                if ignoreNumericComma, i > text.startIndex, text[text.index(before: i)].isNumber,
                   text.dropFirst(text.distance(from: text.startIndex, to: i) + 1).first?.isNumber == true { continue }
                return i
            }
        }
        return nil
    }

    private static func takeString(_ text: String) -> (value: String, rest: String)? {
        guard let range = matchRange(stringPattern, text) else { return nil }
        var escaped = false
        var value = ""
        for ch in text[range].dropFirst().dropLast() {
            if escaped {
                switch ch { case "n": value.append("\n"); case "t": value.append("\t"); case "r": value.append("\r"); default: value.append(ch) }
                escaped = false
            } else if ch == "\\" { escaped = true }
            else { value.append(ch) }
        }
        return (value, trim(String(text[range.upperBound...])))
    }

    private static func isMetadata(_ text: String) -> Bool {
        guard let key = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first else { return false }
        return key.last == ":" && key.first?.isLowercase == true
    }

    private static func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }
    private static func matchRange(_ regex: NSRegularExpression, _ text: String) -> Range<String.Index>? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { Range($0.range, in: text) }
    }
    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool { matchRange(regex, text) != nil }
    private static func warn(_ result: inout LedgerParseResult, _ path: String, _ line: Int, _ message: String) {
        result.document.notices.append(.init(path: path, line: line, message: message))
    }
}

private extension String {
    var nonempty: String? { isEmpty ? nil : self }
}
