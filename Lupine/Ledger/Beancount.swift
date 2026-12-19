import Foundation
import Darwin

struct LedgerParseResult: Sendable {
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
    private static let accountPattern = try! NSRegularExpression(pattern: #"^\p{Lu}[\p{L}\p{N}-]*(?::[\p{Lu}\p{N}][\p{L}\p{N}-]*)+$"#)
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let flags: Set<String> = ["*", "!", "&", "?", "%", "P", "S", "T", "C", "U", "R", "M", "X"]

    // MARK: - Public / Internal API

    static func validAccount(_ text: String) -> Bool {
        var copy = text
        let result = copy.withUTF8 { bytes -> Bool? in
            guard let base = bytes.baseAddress else { return false }
            return validAccountUTF8(base, start: 0, count: bytes.count)
        }
        if let result { return result }
        return matches(accountPattern, text)
    }

    static func validCurrency(_ text: String) -> Bool {
        var copy = text
        return copy.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            return validCurrencyUTF8(base, start: 0, count: bytes.count)
        }
    }

    static func quote(_ text: String) -> String {
        let singleLine = text.components(separatedBy: .newlines).joined(separator: " ")
        return "\"" + singleLine.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func decimal(_ text: String) -> Decimal? {
        var copy = text
        return copy.withUTF8 { bytes -> Decimal? in
            guard let base = bytes.baseAddress else { return nil }
            return measuredDecimalUTF8(bytes, base: base, lo: 0, hi: bytes.count)?.number
        }
    }

    static func parsePosting(_ text: String) -> LedgerPosting? {
        var copy = text
        return copy.withUTF8 { bytes -> LedgerPosting? in
            guard let base = bytes.baseAddress else { return nil }
            var accounts = ByteInterner(capacity: 16)
            var currencies = ByteInterner(capacity: 16)
            let (lo, hi) = trimBounds(base, lo: 0, hi: bytes.count)
            return parsePostingUTF8(bytes, base: base, lo: lo, hi: hi,
                                    accounts: &accounts, currencies: &currencies)?.posting
        }
    }

    private struct SendableChunkOut: @unchecked Sendable {
        let base: UnsafeMutablePointer<(result: LedgerParseResult, hasLateOptions: Bool)?>
    }

    static func parse(_ data: Data, path: String) -> LedgerParseResult {
        let totalCount = data.count
        guard totalCount > 0 else { return LedgerParseResult() }

        let bom = data.withUnsafeBytes { raw -> Int in
            let b = raw.bindMemory(to: UInt8.self)
            return (b.count >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) ? 3 : 0
        }

        // Split large files (>= 512 KB) across CPU cores on top-level dated-directive boundaries.
        if totalCount >= 524_288 {
            let chunks = splitIntoChunks(data, bom: bom, maxChunks: min(8, max(2, totalCount / 393_216)))
            if chunks.count >= 2 {
                let count = chunks.count
                let outPtr = UnsafeMutablePointer<(result: LedgerParseResult, hasLateOptions: Bool)?>.allocate(capacity: count)
                outPtr.initialize(repeating: nil, count: count)
                defer {
                    outPtr.deinitialize(count: count)
                    outPtr.deallocate()
                }
                let outBox = SendableChunkOut(base: outPtr)
                DispatchQueue.concurrentPerform(iterations: count) { i in
                    let chunk = chunks[i]
                    outBox.base[i] = parseSlice(
                        data,
                        path: path,
                        startOffset: chunk.start,
                        endOffset: chunk.end,
                        startLineNumber: chunk.startLine,
                        trackLateOptions: i > 0
                    )
                }
                var anyLateOptions = false
                for i in 1 ..< count {
                    if outPtr[i]?.hasLateOptions == true { anyLateOptions = true; break }
                }
                if !anyLateOptions {
                    return mergeChunks(outPtr, count: count, path: path)
                }
            }
        }

        return parseSlice(data, path: path, startOffset: bom, endOffset: totalCount, startLineNumber: 1, trackLateOptions: false).result
    }

    private struct ByteChunk: Sendable {
        let start: Int
        let end: Int
        let startLine: Int
    }

    private static func splitIntoChunks(_ data: Data, bom: Int, maxChunks: Int) -> [ByteChunk] {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return [] }
            let count = bytes.count
            var splits: [Int] = [bom]
            splits.reserveCapacity(maxChunks + 1)

            for k in 1 ..< maxChunks {
                let target = bom + ((count - bom) * k) / maxChunks
                guard target > splits[splits.count - 1] else { continue }
                var pos = target
                while pos < count {
                    guard let found = memchr(base + pos, 10, count - pos) else {
                        pos = count
                        break
                    }
                    let nl = UnsafePointer<UInt8>(found.assumingMemoryBound(to: UInt8.self)) - base
                    let next = nl + 1
                    // Any line beginning with an ASCII digit at column 0 starts a fresh top-level directive.
                    if next < count && base[next] >= 48 && base[next] <= 57 {
                        if next > splits[splits.count - 1] {
                            splits.append(next)
                        }
                        break
                    }
                    pos = next
                }
            }
            splits.append(count)
            guard splits.count >= 3 else { return [] }

            var chunks: [ByteChunk] = []
            chunks.reserveCapacity(splits.count - 1)
            var currentLine = 1
            for i in 0 ..< (splits.count - 1) {
                let s = splits[i]
                let e = splits[i + 1]
                chunks.append(ByteChunk(start: s, end: e, startLine: currentLine))
                if i + 2 < splits.count {
                    // Count newlines in s..<e using SIMD memchr.
                    var p = s
                    var nlCount = 0
                    while p < e, let found = memchr(base + p, 10, e - p) {
                        nlCount += 1
                        p = (UnsafePointer<UInt8>(found.assumingMemoryBound(to: UInt8.self)) - base) + 1
                    }
                    currentLine += nlCount
                }
            }
            return chunks
        }
    }

    private static func mergeChunks(
        _ ptr: UnsafeMutablePointer<(result: LedgerParseResult, hasLateOptions: Bool)?>,
        count: Int,
        path: String
    ) -> LedgerParseResult {
        var merged = ptr[0]!.result
        var totalTxns = merged.document.transactions.count
        var totalPrices = merged.document.prices.count
        var totalChecks = merged.checks.count
        for i in 1 ..< count {
            guard let chunk = ptr[i]?.result else { continue }
            totalTxns += chunk.document.transactions.count
            totalPrices += chunk.document.prices.count
            totalChecks += chunk.checks.count
        }
        if totalTxns > merged.document.transactions.count {
            merged.document.transactions.reserveCapacity(totalTxns)
        }
        if totalPrices > merged.document.prices.count {
            merged.document.prices.reserveCapacity(totalPrices)
        }
        if totalChecks > merged.checks.count {
            merged.checks.reserveCapacity(totalChecks)
        }

        var hasPriceFile = !merged.document.priceFiles.isEmpty
        for i in 1 ..< count {
            guard let chunk = ptr[i]?.result else { continue }
            if !chunk.includes.isEmpty { merged.includes.append(contentsOf: chunk.includes) }
            if !chunk.checks.isEmpty { merged.checks.append(contentsOf: chunk.checks) }
            if !chunk.document.transactions.isEmpty { merged.document.transactions.append(contentsOf: chunk.document.transactions) }
            if !chunk.document.notes.isEmpty { merged.document.notes.append(contentsOf: chunk.document.notes) }
            if !chunk.document.prices.isEmpty {
                merged.document.prices.append(contentsOf: chunk.document.prices)
                if !hasPriceFile {
                    merged.document.priceFiles.append(path)
                    hasPriceFile = true
                }
            }
            if !chunk.document.commodityPrices.isEmpty {
                merged.document.commodityPrices.merge(chunk.document.commodityPrices) { _, newer in newer }
            }
            merged.document.datedEntries.formUnion(chunk.document.datedEntries)
            if !chunk.document.notices.isEmpty { merged.document.notices.append(contentsOf: chunk.document.notices) }
            for (name, account) in chunk.document.accounts {
                if let prev = merged.document.accounts[name] {
                    merged.document.accounts[name] = LedgerAccount(
                        name: name,
                        opened: account.opened ?? prev.opened,
                        closed: account.closed ?? prev.closed,
                        currencies: !account.currencies.isEmpty ? account.currencies : prev.currencies,
                        booking: account.booking ?? prev.booking
                    )
                } else {
                    merged.document.accounts[name] = account
                }
            }
            if !chunk.document.presentation.collapseMetadata.isEmpty {
                merged.document.presentation.collapseMetadata.merge(chunk.document.presentation.collapseMetadata) { _, newer in newer }
            }
            if !chunk.document.acb.accountRoots.isEmpty { merged.document.acb.accountRoots.formUnion(chunk.document.acb.accountRoots) }
            if !chunk.document.acb.residencyDates.isEmpty { merged.document.acb.residencyDates.formUnion(chunk.document.acb.residencyDates) }
            if !chunk.document.acb.openingValues.isEmpty { merged.document.acb.openingValues.append(contentsOf: chunk.document.acb.openingValues) }
            if chunk.document.budget.isConfigured || !chunk.document.budget.files.isEmpty || !chunk.document.budget.currencies.isEmpty
                || !chunk.document.budget.ignoreAccounts.isEmpty || !chunk.document.budget.incomeAccounts.isEmpty
                || !chunk.document.budget.mappings.isEmpty || chunk.document.budget.monthsAhead != nil
                || chunk.document.budget.allowNegativeRollover != nil || chunk.document.budget.includeStartingBalance != nil {
                merged.document.budget.merge(chunk.document.budget)
            }
        }
        return merged
    }

    private static func parseSlice(
        _ data: Data,
        path: String,
        startOffset: Int,
        endOffset: Int,
        startLineNumber: Int,
        trackLateOptions: Bool
    ) -> (result: LedgerParseResult, hasLateOptions: Bool) {
        var result = LedgerParseResult()
        var hasLateOptions = false
        let sliceLen = endOffset - startOffset
        guard sliceLen > 0 else { return (result, false) }

        let dataStartIndex = data.startIndex

        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = bytes.baseAddress else { return }

            var cursor = LineCursor(base: base, count: endOffset, pos: startOffset, lineNumber: startLineNumber)

            // Reserve heuristically for transaction-heavy vs price-heavy chunks.
            if sliceLen > 4096 {
                var probe = cursor
                var probePrices = 0
                var probeLines = 0
                while probeLines < 8, let pl = probe.next() {
                    if pl.start == pl.textEnd || isIndented(base, lo: pl.start, hi: pl.textEnd) || base[pl.start] == 0x3B { continue }
                    probeLines += 1
                    let fEnd = scanTokenEnd(base, from: pl.start, limit: pl.textEnd)
                    let w2Start = skipWhitespace(base, from: fEnd, limit: pl.textEnd)
                    let w2End = scanTokenEnd(base, from: w2Start, limit: pl.textEnd)
                    if w2End - w2Start == 5 && bytesEqual(base, w2Start, "price") { probePrices += 1 }
                }
                if probeLines > 0 && probePrices * 2 >= probeLines {
                    result.document.prices.reserveCapacity(sliceLen / 55)
                } else {
                    result.document.transactions.reserveCapacity(sliceLen / 110)
                }
            }

            var accountInterner = ByteInterner(capacity: 128)
            var currencyInterner = ByteInterner(capacity: 32)
            var payeeInterner = ByteInterner(capacity: 256, maxEntries: 512)
            var txLines: [ByteLine] = []
            txLines.reserveCapacity(16)
            var recordedPriceFile = false
            var lastDateKey: Int32 = -1
            var lastDate = Date.distantPast
            var lastDatedInserted: Date? = nil
            let idPrefixBytes = Array((path + ":").utf8)
            var idScratch: [UInt8] = []
            idScratch.reserveCapacity(idPrefixBytes.count + 12)

            @inline(__always)
            func makeTxID(_ lineNum: Int) -> String {
                idScratch.removeAll(keepingCapacity: true)
                idScratch.append(contentsOf: idPrefixBytes)
                let numStart = idScratch.count
                var n = lineNum
                if n == 0 {
                    idScratch.append(48)
                } else {
                    while n > 0 {
                        idScratch.append(UInt8(48 + (n % 10)))
                        n /= 10
                    }
                    var lo = numStart
                    var hi = idScratch.count - 1
                    while lo < hi {
                        idScratch.swapAt(lo, hi)
                        lo += 1
                        hi -= 1
                    }
                }
                return String(decoding: idScratch, as: UTF8.self)
            }

            @inline(__always)
            func recordDated(_ date: Date) {
                if lastDatedInserted != date {
                    result.document.datedEntries.insert(date)
                    lastDatedInserted = date
                }
            }

            @inline(__always)
            func sliceData(_ lo: Int, _ hi: Int) -> Data {
                data[(dataStartIndex + lo) ..< (dataStartIndex + hi)]
            }

            @inline(__always)
            func parseCachedDate(_ start: Int, _ count: Int) -> Date? {
                guard count == 10, base[start + 4] == 45, base[start + 7] == 45 else { return nil }
                let y0 = Int(base[start]) - 48
                let y1 = Int(base[start + 1]) - 48
                let y2 = Int(base[start + 2]) - 48
                let y3 = Int(base[start + 3]) - 48
                let m0 = Int(base[start + 5]) - 48
                let m1 = Int(base[start + 6]) - 48
                let d0 = Int(base[start + 8]) - 48
                let d1 = Int(base[start + 9]) - 48
                guard (y0 | y1 | y2 | y3 | m0 | m1 | d0 | d1) >= 0,
                      y0 <= 9, y1 <= 9, y2 <= 9, y3 <= 9,
                      m0 <= 9, m1 <= 9, d0 <= 9, d1 <= 9 else { return nil }
                let y = y0 * 1000 + y1 * 100 + y2 * 10 + y3
                let m = m0 * 10 + m1
                let d = d0 * 10 + d1
                let key = Int32(y * 10_000 + m * 100 + d)
                if key == lastDateKey { return lastDate }
                guard let parsed = LedgerDates.date(year: y, month: m, day: d) else { return nil }
                lastDateKey = key
                lastDate = parsed
                return parsed
            }

            while let line = cursor.next() {
                // Skip empty, comment-only, or indented lines at top level.
                if line.start == line.textEnd { continue }
                if isIndented(base, lo: line.start, hi: line.textEnd) { continue }
                if base[line.start] == 0x3B { continue } // leading ';' comment

                let (cleanLo, cleanHi) = cleanBounds(base, lo: line.start, hi: line.textEnd)
                if cleanLo >= cleanHi { continue }

                let lineNumber = line.number
                let firstEnd = scanTokenEnd(base, from: cleanLo, limit: cleanHi)
                let firstLen = firstEnd - cleanLo
                let firstByte = base[cleanLo]

                // Fast dispatch: dated directives start with an ASCII digit (99% of lines).
                if firstByte < 48 || firstByte > 57 {
                    // Check "include", "option", "plugin"
                    if firstLen == 7 && bytesEqual(base, cleanLo, "include") {
                        let (restLo, restHi) = trimBounds(base, lo: firstEnd, hi: cleanHi)
                        if restLo < restHi,
                           let token = takeStringUTF8(base, lo: restLo, hi: restHi),
                           token.restLo >= restHi {
                            result.includes.append((token.value, lineNumber))
                        } else {
                            warn(&result, path, lineNumber, "Invalid include.")
                        }
                        continue
                    }
                    if firstLen == 6 && bytesEqual(base, cleanLo, "option") {
                        if trackLateOptions { hasLateOptions = true }
                        let (restLo, restHi) = trimBounds(base, lo: firstEnd, hi: cleanHi)
                        if let key = takeStringUTF8(base, lo: restLo, hi: restHi),
                           let value = takeStringUTF8(base, lo: key.restLo, hi: restHi),
                           value.restLo >= restHi {
                            applyOption(key.value, value.value, to: &result.document)
                        }
                        continue
                    }
                    if firstLen == 6 && bytesEqual(base, cleanLo, "plugin") {
                        if trackLateOptions { hasLateOptions = true }
                        let (restLo, restHi) = trimBounds(base, lo: firstEnd, hi: cleanHi)
                        if let plugin = takeStringUTF8(base, lo: restLo, hi: restHi) {
                            switch plugin.value {
                            case "beancount.plugins.implicit_prices":
                                result.document.booking.implicitPrices = true
                            case "plugins.auto_open_subaccounts":
                                let config = takeStringUTF8(base, lo: plugin.restLo, hi: restHi)?.value ?? ""
                                result.document.booking.autoOpenParents.formUnion(
                                    config.split { $0.isWhitespace || ",[](){}\"'".contains($0) }
                                        .map(String.init).filter(validAccount)
                                )
                            default:
                                warn(&result, path, lineNumber, "Plugin not supported on iPhone: \(plugin.value).")
                            }
                        }
                        continue
                    }
                    continue
                }

                // Must match ^[0-9]{4}-[0-9]{2}-[0-9]{2}$
                guard isDatePatternUTF8(base, start: cleanLo, count: firstLen) else { continue }

                let word2Start = skipWhitespace(base, from: firstEnd, limit: cleanHi)
                guard let date = parseCachedDate(cleanLo, firstLen), word2Start < cleanHi else {
                    warn(&result, path, lineNumber, "Invalid dated directive.")
                    continue
                }
                let word2End = scanTokenEnd(base, from: word2Start, limit: cleanHi)
                let flagLen = word2End - word2Start
                let bodyLo = skipWhitespace(base, from: word2End, limit: cleanHi)

                // Transaction: flag is 1-char Beancount flag or "txn"
                let isTxnFlag = (flagLen == 1 && isFlagByte(base[word2Start]))
                    || (flagLen == 3 && base[word2Start] == 116 && base[word2Start + 1] == 120 && base[word2Start + 2] == 110)

                if isTxnFlag {
                    txLines.removeAll(keepingCapacity: true)
                    var lastIndentedEnd = line.rawEnd
                    var lastIndentedCount = 0

                    // Blank lines between postings are tolerated; do not claim trailing separators.
                    while let next = cursor.peek() {
                        if isIndented(base, lo: next.start, hi: next.textEnd) {
                            _ = cursor.next()
                            txLines.append(next)
                            lastIndentedEnd = next.rawEnd
                            lastIndentedCount = txLines.count
                        } else if isBlankLine(base, lo: next.start, hi: next.textEnd) {
                            _ = cursor.next()
                            txLines.append(next)
                        } else {
                            break
                        }
                    }

                    let range = line.start ..< lastIndentedEnd
                    let source = LedgerSource(path: path, line: lineNumber, bytes: range, original: sliceData(range.lowerBound, range.upperBound))

                    guard let header = transactionHeaderUTF8(base, lo: bodyLo, hi: cleanHi, payees: &payeeInterner) else {
                        warn(&result, path, lineNumber, "Invalid transaction header.")
                        continue
                    }

                    var postings: [LedgerPosting] = []
                    postings.reserveCapacity(max(2, lastIndentedCount))
                    var txMeta: [String: String] = [:]
                    var valid = true
                    var hasCostOrMissing = false

                    for i in 0 ..< lastIndentedCount {
                        let pline = txLines[i]
                        let (pLo, pHi) = cleanBounds(base, lo: pline.start, hi: pline.textEnd)
                        if pLo >= pHi { continue }
                        if isMetadataUTF8(base, lo: pLo, hi: pHi) {
                            if let colon = findByte(base, byte: 0x3A, lo: pLo, hi: pHi) {
                                let key = makeString(base, lo: pLo, hi: colon)
                                let (vLo, vHi) = trimBounds(base, lo: colon + 1, hi: pHi)
                                let val: String
                                if vLo < vHi, let quoted = takeStringUTF8(base, lo: vLo, hi: vHi) {
                                    val = quoted.value
                                } else {
                                    val = makeString(base, lo: vLo, hi: vHi)
                                }
                                if postings.isEmpty {
                                    txMeta[key] = val
                                } else {
                                    postings[postings.count - 1].meta[key] = val
                                }
                            }
                            continue
                        }
                        if let parsed = parsePostingUTF8(bytes, base: base, lo: pLo, hi: pHi,
                                                         accounts: &accountInterner, currencies: &currencyInterner) {
                            if parsed.posting.cost != nil || parsed.posting.units == nil {
                                hasCostOrMissing = true
                            }
                            postings.append(parsed.posting)
                            if parsed.needsAccountRegistration {
                                if result.document.accounts[parsed.posting.account] == nil {
                                    result.document.accounts[parsed.posting.account] = LedgerAccount(name: parsed.posting.account)
                                }
                                accountInterner.markRegistered(slot: parsed.accountSlot)
                            }
                        } else {
                            warn(&result, path, pline.number, "Unrecognized posting; transaction omitted.")
                            valid = false
                        }
                    }

                    if valid {
                        recordDated(date)
                        let txFlag: String
                        if flagLen == 3 {
                            txFlag = "*"
                        } else {
                            txFlag = staticFlagString(base[word2Start])
                        }
                        let prebalanced = !hasCostOrMissing && checkFastExactBalance(postings)
                        result.document.transactions.append(.init(
                            id: makeTxID(lineNumber),
                            date: date,
                            flag: txFlag,
                            payee: header.payee,
                            narration: header.narration,
                            tags: header.tags,
                            postings: postings,
                            meta: txMeta,
                            source: source,
                            prebalanced: prebalanced
                        ))
                    }
                    continue
                }

                // Non-transaction dated directives
                guard bodyLo < cleanHi else {
                    let flagStr = makeString(base, lo: word2Start, hi: word2End)
                    warn(&result, path, lineNumber, "Missing \(flagStr) details.")
                    continue
                }
                let nameEnd = scanTokenEnd(base, from: bodyLo, limit: cleanHi)
                let restLo = skipWhitespace(base, from: nameEnd, limit: cleanHi)

                if flagLen == 5 && bytesEqual(base, word2Start, "price") {
                    if let currency = currencyInterner.intern(base, start: bodyLo, count: nameEnd - bodyLo, validate: {
                           validCurrencyUTF8(base, start: bodyLo, count: nameEnd - bodyLo)
                       }),
                       let quote = measuredMoneyUTF8(bytes, base: base, lo: restLo, hi: cleanHi, currencies: &currencyInterner)?.0,
                       quote.number >= 0 {
                        recordDated(date)
                        result.document.prices.append(.init(date: date, currency: currency, quote: quote))
                        if !recordedPriceFile {
                            result.document.priceFiles.append(path)
                            recordedPriceFile = true
                        }
                    } else {
                        warn(&result, path, lineNumber, "Invalid price.")
                    }
                    continue
                }

                if (flagLen == 4 && bytesEqual(base, word2Start, "open"))
                    || (flagLen == 5 && bytesEqual(base, word2Start, "close")) {
                    let isOpen = (flagLen == 4)
                    guard let (name, slot, _) = accountInterner.internWithSlot(base, start: bodyLo, count: nameEnd - bodyLo, validate: {
                        validAccountSlice(base, start: bodyLo, count: nameEnd - bodyLo)
                    }) else {
                        warn(&result, path, lineNumber, "Invalid account.")
                        continue
                    }
                    recordDated(date)
                    var account = result.document.accounts[name] ?? LedgerAccount(name: name)
                    if isOpen {
                        account.opened = date
                        let rest = makeString(base, lo: restLo, hi: cleanHi)
                        let split = rest.split(separator: "\"", maxSplits: 1, omittingEmptySubsequences: false)
                        account.currencies = split.first?.split(separator: ",").map { trim(String($0)) }.filter(validCurrency) ?? []
                        account.booking = rest.firstIndex(of: "\"").flatMap { takeString(String(rest[$0...]))?.value }
                        let metadata = followingMetadataUTF8(base: base, cursor: cursor)
                        if let value = metadata["fava-collapse"] ?? metadata["fava-collapse-account"], let flag = bool(value) {
                            result.document.presentation.collapseMetadata[name] = flag
                        }
                    } else {
                        account.closed = date
                    }
                    result.document.accounts[name] = account
                    accountInterner.markRegistered(slot: slot)
                    continue
                }

                if flagLen == 7 && bytesEqual(base, word2Start, "balance") {
                    guard let (name, _, _) = accountInterner.internWithSlot(base, start: bodyLo, count: nameEnd - bodyLo, validate: {
                        validAccountSlice(base, start: bodyLo, count: nameEnd - bodyLo)
                    }) else {
                        warn(&result, path, lineNumber, "Invalid balance assertion.")
                        continue
                    }
                    if let tilde = findByte(base, byte: 0x7E, lo: restLo, hi: cleanHi) {
                        let (lhsLo, lhsHi) = trimBounds(base, lo: restLo, hi: tilde)
                        let (rhsLo, rhsHi) = trimBounds(base, lo: tilde + 1, hi: cleanHi)
                        if let tolerance = measuredMoneyUTF8(bytes, base: base, lo: rhsLo, hi: rhsHi, currencies: &currencyInterner)?.0,
                           let number = measuredDecimalUTF8(bytes, base: base, lo: lhsLo, hi: lhsHi)?.number,
                           tolerance.number >= 0 {
                            recordDated(date)
                            result.checks.append(.init(
                                date: date,
                                account: name,
                                kind: .balance(.init(number: number, currency: tolerance.currency), tolerance: tolerance.number, places: 0),
                                path: path,
                                line: lineNumber
                            ))
                        } else {
                            warn(&result, path, lineNumber, "Invalid balance assertion.")
                        }
                    } else if let (amount, places) = measuredMoneyUTF8(bytes, base: base, lo: restLo, hi: cleanHi, currencies: &currencyInterner) {
                        recordDated(date)
                        result.checks.append(.init(
                            date: date,
                            account: name,
                            kind: .balance(amount, tolerance: nil, places: places),
                            path: path,
                            line: lineNumber
                        ))
                    } else {
                        warn(&result, path, lineNumber, "Invalid balance assertion.")
                    }
                    continue
                }

                if flagLen == 3 && bytesEqual(base, word2Start, "pad") {
                    if let (name, slot1, needs1) = accountInterner.internWithSlot(base, start: bodyLo, count: nameEnd - bodyLo, validate: {
                           validAccountSlice(base, start: bodyLo, count: nameEnd - bodyLo)
                       }),
                       let (sourceName, slot2, needs2) = accountInterner.internWithSlot(base, start: restLo, count: cleanHi - restLo, validate: {
                           validAccountSlice(base, start: restLo, count: cleanHi - restLo)
                       }) {
                        recordDated(date)
                        result.checks.append(.init(date: date, account: name, kind: .pad(source: sourceName), path: path, line: lineNumber))
                        if needs1 {
                            if result.document.accounts[name] == nil { result.document.accounts[name] = LedgerAccount(name: name) }
                            accountInterner.markRegistered(slot: slot1)
                        }
                        if needs2 {
                            if result.document.accounts[sourceName] == nil { result.document.accounts[sourceName] = LedgerAccount(name: sourceName) }
                            accountInterner.markRegistered(slot: slot2)
                        }
                    } else {
                        warn(&result, path, lineNumber, "Invalid pad.")
                    }
                    continue
                }

                if flagLen == 6 && bytesEqual(base, word2Start, "custom") {
                    var endByte = line.rawEnd
                    let metadata = followingMetadataUTF8(base: base, cursor: cursor)
                    while let next = cursor.peek(), isIndented(base, lo: next.start, hi: next.textEnd) {
                        _ = cursor.next()
                        let (cLo, cHi) = cleanBounds(base, lo: next.start, hi: next.textEnd)
                        if cLo < cHi { endByte = next.rawEnd }
                    }
                    let range = line.start ..< endByte
                    let source = LedgerSource(path: path, line: lineNumber, bytes: range, original: sliceData(range.lowerBound, range.upperBound))
                    let body = makeString(base, lo: bodyLo, hi: cleanHi)
                    let directiveName = takeString(body)?.value
                    if trackLateOptions && directiveName == "fava-option" { hasLateOptions = true }
                    if directiveName != "fava-option" && directiveName != "fava-extension" {
                        recordDated(date)
                    }
                    if let message = applyCustom(body, date: date, metadata: metadata, source: source, to: &result.document) {
                        warn(&result, path, lineNumber, message)
                    }
                    continue
                }

                if flagLen == 9 && bytesEqual(base, word2Start, "commodity") {
                    if let name = currencyInterner.intern(base, start: bodyLo, count: nameEnd - bodyLo, validate: {
                        validCurrencyUTF8(base, start: bodyLo, count: nameEnd - bodyLo)
                    }) {
                        recordDated(date)
                        let metadata = followingMetadataUTF8(base: base, cursor: cursor)
                        if let raw = metadata["price"], let spec = takeString(raw)?.value {
                            let sources = parsePriceSources(spec)
                            if !sources.isEmpty { result.document.commodityPrices[name] = sources }
                        }
                    }
                    continue
                }

                if flagLen == 4 && bytesEqual(base, word2Start, "note") {
                    recordDated(date)
                    if let (name, _, _) = accountInterner.internWithSlot(base, start: bodyLo, count: nameEnd - bodyLo, validate: {
                           validAccountSlice(base, start: bodyLo, count: nameEnd - bodyLo)
                       }),
                       let comment = takeStringUTF8(base, lo: restLo, hi: cleanHi) {
                        result.document.notes.append(.init(date: date, account: name, comment: comment.value, path: path, line: lineNumber))
                    }
                    continue
                }

                if (flagLen == 5 && (bytesEqual(base, word2Start, "event") || bytesEqual(base, word2Start, "query")))
                    || (flagLen == 8 && bytesEqual(base, word2Start, "document")) {
                    recordDated(date)
                    continue
                }

                let flagStr = makeString(base, lo: word2Start, hi: word2End)
                warn(&result, path, lineNumber, "Unsupported directive: \(flagStr).")
            }
        }
        return (result, hasLateOptions)
    }

    // MARK: - Line Cursor & Interner

    private struct ByteLine {
        let start: Int
        let textEnd: Int
        let rawEnd: Int
        let number: Int
    }

    private struct LineCursor {
        let base: UnsafePointer<UInt8>
        let count: Int
        var pos: Int
        var lineNumber: Int

        @inline(__always)
        func peek() -> ByteLine? {
            guard pos < count else { return nil }
            let start = pos
            let rem = count - start
            if let found = memchr(base + start, 10, rem) {
                let nl = UnsafePointer<UInt8>(found.assumingMemoryBound(to: UInt8.self)) - base
                let textEnd = (nl > start && base[nl - 1] == 13) ? nl - 1 : nl
                return ByteLine(start: start, textEnd: textEnd, rawEnd: nl + 1, number: lineNumber)
            }
            return ByteLine(start: start, textEnd: count, rawEnd: count, number: lineNumber)
        }

        @inline(__always)
        mutating func next() -> ByteLine? {
            guard let line = peek() else { return nil }
            pos = line.rawEnd
            lineNumber += 1
            return line
        }
    }

    private struct ByteInterner {
        private struct Slot {
            var start: Int32 = -1
            var count: Int32 = 0
            var registered = false
            var hash: UInt64 = 0
            var value: String = ""
        }

        private var slots: [Slot]
        private var mask: Int
        private var used = 0
        private let maxEntries: Int

        init(capacity: Int, maxEntries: Int = Int.max) {
            var cap = 16
            while cap < capacity { cap <<= 1 }
            slots = Array(repeating: Slot(), count: cap)
            mask = cap - 1
            self.maxEntries = maxEntries
        }

        @inline(__always)
        mutating func internUnchecked(_ base: UnsafePointer<UInt8>, start: Int, count: Int) -> String {
            guard count > 0 else { return "" }
            guard count <= 64 else {
                return String(decoding: UnsafeBufferPointer(start: base + start, count: count), as: UTF8.self)
            }
            let h = Self.fnv1a(base, start: start, count: count)
            var idx = Int(truncatingIfNeeded: h) & mask
            while true {
                let slot = slots[idx]
                if slot.start == -1 { break }
                if slot.hash == h && Int(slot.count) == count
                    && memcmp(base + Int(slot.start), base + start, count) == 0 {
                    return slot.value
                }
                idx = (idx + 1) & mask
            }
            let value = String(decoding: UnsafeBufferPointer(start: base + start, count: count), as: UTF8.self)
            if used < maxEntries {
                if (used + 1) * 4 >= slots.count * 3 {
                    grow(base: base)
                    idx = Int(truncatingIfNeeded: h) & mask
                    while slots[idx].start != -1 { idx = (idx + 1) & mask }
                }
                slots[idx] = Slot(start: Int32(start), count: Int32(count), registered: false, hash: h, value: value)
                used += 1
            }
            return value
        }

        @inline(__always)
        private static func fnv1a(_ base: UnsafePointer<UInt8>, start: Int, count: Int) -> UInt64 {
            var h: UInt64 = 14_695_981_039_346_656_037
            let ptr = base + start
            var i = 0
            while i < count {
                h = (h ^ UInt64(ptr[i])) &* 1_099_511_628_211
                i += 1
            }
            return h
        }

        @inline(__always)
        mutating func intern(_ base: UnsafePointer<UInt8>, start: Int, count: Int,
                             validate: () -> Bool) -> String? {
            internWithSlot(base, start: start, count: count, validate: validate)?.0
        }

        @inline(__always)
        mutating func internWithSlot(_ base: UnsafePointer<UInt8>, start: Int, count: Int,
                                     validate: () -> Bool) -> (String, Int, Bool)? {
            guard count > 0 else { return nil }
            let h = Self.fnv1a(base, start: start, count: count)
            var idx = Int(truncatingIfNeeded: h) & mask
            while true {
                let slot = slots[idx]
                if slot.start == -1 { break }
                if slot.hash == h && Int(slot.count) == count
                    && memcmp(base + Int(slot.start), base + start, count) == 0 {
                    return (slot.value, idx, !slot.registered)
                }
                idx = (idx + 1) & mask
            }
            guard validate() else { return nil }
            let value = String(decoding: UnsafeBufferPointer(start: base + start, count: count), as: UTF8.self)
            if (used + 1) * 4 >= slots.count * 3 {
                grow(base: base)
                idx = Int(truncatingIfNeeded: h) & mask
                while slots[idx].start != -1 { idx = (idx + 1) & mask }
            }
            slots[idx] = Slot(start: Int32(start), count: Int32(count), registered: false, hash: h, value: value)
            used += 1
            return (value, idx, true)
        }

        @inline(__always)
        mutating func markRegistered(slot: Int) {
            slots[slot].registered = true
        }

        private mutating func grow(base: UnsafePointer<UInt8>) {
            let old = slots
            let newCap = old.count * 2
            slots = Array(repeating: Slot(), count: newCap)
            mask = newCap - 1
            for slot in old where slot.start != -1 {
                var idx = Int(truncatingIfNeeded: slot.hash) & mask
                while slots[idx].start != -1 { idx = (idx + 1) & mask }
                slots[idx] = slot
            }
        }
    }

    // MARK: - Byte-Level Lexing & Validation

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09
    }

    @inline(__always)
    private static func isIndented(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int) -> Bool {
        guard lo < hi else { return false }
        let b = base[lo]
        if b == 0x20 || b == 0x09 || b == 0x0B || b == 0x0C { return true }
        if b < 0x80 { return false }
        let s = makeString(base, lo: lo, hi: min(hi, lo + 4))
        return s.first?.isWhitespace == true
    }

    @inline(__always)
    private static func isBlankLine(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int) -> Bool {
        var i = lo
        while i < hi {
            let b = base[i]
            if b == 0x20 || b == 0x09 {
                i += 1
            } else if b < 0x80 {
                return false
            } else {
                return makeString(base, lo: i, hi: hi).trimmingCharacters(in: .whitespaces).isEmpty
            }
        }
        return true
    }

    @inline(__always)
    private static func skipWhitespace(_ base: UnsafePointer<UInt8>, from lo: Int, limit hi: Int) -> Int {
        var i = lo
        while i < hi {
            let b = base[i]
            if b == 0x20 || b == 0x09 {
                i += 1
            } else if b < 0x80 {
                break
            } else {
                // Handle non-ASCII whitespace (e.g. NBSP 0xC2 0xA0)
                if b == 0xC2 && i + 1 < hi && base[i + 1] == 0xA0 {
                    i += 2
                } else {
                    break
                }
            }
        }
        return i
    }

    @inline(__always)
    private static func trimBounds(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int) -> (Int, Int) {
        let a = skipWhitespace(base, from: lo, limit: hi)
        var b = hi
        while b > a {
            let c = base[b - 1]
            if c == 0x20 || c == 0x09 {
                b -= 1
            } else if c == 0xA0 && b - 2 >= a && base[b - 2] == 0xC2 {
                b -= 2
            } else {
                break
            }
        }
        return (a, b)
    }

    @inline(__always)
    private static func scanTokenEnd(_ base: UnsafePointer<UInt8>, from lo: Int, limit hi: Int) -> Int {
        var i = lo
        while i < hi {
            let b = base[i]
            if b == 0x20 || b == 0x09 { break }
            if b == 0xC2 && i + 1 < hi && base[i + 1] == 0xA0 { break }
            i += 1
        }
        return i
    }

    @inline(__always)
    private static func cleanBounds(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int) -> (Int, Int) {
        // Fast SIMD check: 99% of lines contain no ';' comment delimiter.
        guard lo < hi, memchr(base + lo, 0x3B, hi - lo) != nil else {
            return trimBounds(base, lo: lo, hi: hi)
        }
        var quoted = false
        var escaped = false
        var i = lo
        while i < hi {
            let b = base[i]
            if escaped {
                escaped = false
            } else if quoted && b == 0x5C {
                escaped = true
            } else if b == 0x22 {
                quoted.toggle()
            } else if !quoted && b == 0x3B {
                return trimBounds(base, lo: lo, hi: i)
            }
            i += 1
        }
        return trimBounds(base, lo: lo, hi: hi)
    }

    @inline(__always)
    private static func findByte(_ base: UnsafePointer<UInt8>, byte: UInt8, lo: Int, hi: Int) -> Int? {
        guard lo < hi else { return nil }
        if let found = memchr(base + lo, Int32(byte), hi - lo) {
            return UnsafePointer<UInt8>(found.assumingMemoryBound(to: UInt8.self)) - base
        }
        return nil
    }

    @inline(__always)
    private static func outsideQuotesUTF8(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int,
                                          delimiter: UInt8, ignoreNumericComma: Bool = false) -> Int? {
        var quoted = false
        var escaped = false
        var i = lo
        while i < hi {
            let b = base[i]
            if escaped {
                escaped = false
            } else if quoted && b == 0x5C {
                escaped = true
            } else if b == 0x22 {
                quoted.toggle()
            } else if !quoted && b == delimiter {
                if ignoreNumericComma && i > lo && i + 1 < hi
                    && base[i - 1] >= 48 && base[i - 1] <= 57
                    && base[i + 1] >= 48 && base[i + 1] <= 57 {
                    i += 1
                    continue
                }
                return i
            }
            i += 1
        }
        return nil
    }

    @inline(__always)
    private static func bytesEqual(_ base: UnsafePointer<UInt8>, _ offset: Int, _ literal: StaticString) -> Bool {
        memcmp(base + offset, literal.utf8Start, literal.utf8CodeUnitCount) == 0
    }

    @inline(__always)
    private static func makeString(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int) -> String {
        guard lo < hi else { return "" }
        return String(decoding: UnsafeBufferPointer(start: base + lo, count: hi - lo), as: UTF8.self)
    }

    @inline(__always)
    private static func isDatePatternUTF8(_ base: UnsafePointer<UInt8>, start: Int, count: Int) -> Bool {
        guard count == 10, base[start + 4] == 45, base[start + 7] == 45 else { return false }
        return base[start] >= 48 && base[start] <= 57
            && base[start + 1] >= 48 && base[start + 1] <= 57
            && base[start + 2] >= 48 && base[start + 2] <= 57
            && base[start + 3] >= 48 && base[start + 3] <= 57
            && base[start + 5] >= 48 && base[start + 5] <= 57
            && base[start + 6] >= 48 && base[start + 6] <= 57
            && base[start + 8] >= 48 && base[start + 8] <= 57
            && base[start + 9] >= 48 && base[start + 9] <= 57
    }

    @inline(__always)
    private static func isFlagByte(_ b: UInt8) -> Bool {
        switch b {
        case 42, 33, 38, 63, 37, 80, 83, 84, 67, 85, 82, 77, 88: // * ! & ? % P S T C U R M X
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func staticFlagString(_ b: UInt8) -> String {
        switch b {
        case 42: return "*"
        case 33: return "!"
        case 38: return "&"
        case 63: return "?"
        case 37: return "%"
        case 80: return "P"
        case 83: return "S"
        case 84: return "T"
        case 67: return "C"
        case 85: return "U"
        case 82: return "R"
        case 77: return "M"
        case 88: return "X"
        default: return String(UnicodeScalar(b))
        }
    }

    /// Returns `true`/`false` for pure ASCII accounts; returns `nil` if non-ASCII bytes require Unicode regex validation.
    @inline(__always)
    private static func validAccountUTF8(_ base: UnsafePointer<UInt8>, start: Int, count: Int) -> Bool? {
        guard count >= 3 else { return false }
        let first = base[start]
        if first >= 0x80 { return nil }
        // First segment must start with uppercase letter [A-Z]
        guard first >= 65 && first <= 90 else { return false }
        var hasColon = false
        var segmentStart = false
        var i = start + 1
        let end = start + count
        while i < end {
            let b = base[i]
            if b >= 0x80 { return nil }
            if b == 58 { // ':'
                if segmentStart { return false }
                hasColon = true
                segmentStart = true
            } else if segmentStart {
                // Subsequent segment starts with [A-Z0-9]
                guard (b >= 65 && b <= 90) || (b >= 48 && b <= 57) else { return false }
                segmentStart = false
            } else {
                // Segment continuation: [A-Za-z0-9-]
                guard (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 45 else { return false }
            }
            i += 1
        }
        return hasColon && !segmentStart
    }

    @inline(__always)
    private static func validAccountSlice(_ base: UnsafePointer<UInt8>, start: Int, count: Int) -> Bool {
        if let ascii = validAccountUTF8(base, start: start, count: count) { return ascii }
        return matches(accountPattern, makeString(base, lo: start, hi: start + count))
    }

    /// Exact equivalent of `^[A-Z](?:[A-Z0-9'._-]*[A-Z0-9])?$`.
    @inline(__always)
    private static func validCurrencyUTF8(_ base: UnsafePointer<UInt8>, start: Int, count: Int) -> Bool {
        guard count >= 1 else { return false }
        let first = base[start]
        guard first >= 65 && first <= 90 else { return false }
        if count == 1 { return true }
        let last = base[start + count - 1]
        guard (last >= 65 && last <= 90) || (last >= 48 && last <= 57) else { return false }
        var i = start + 1
        let limit = start + count - 1
        while i < limit {
            let b = base[i]
            guard (b >= 65 && b <= 90) || (b >= 48 && b <= 57)
                || b == 39 || b == 46 || b == 95 || b == 45 else { return false } // ' . _ -
            i += 1
        }
        return true
    }

    @inline(__always)
    private static func isMetadataUTF8(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int) -> Bool {
        guard lo < hi else { return false }
        let b0 = base[lo]
        if b0 < 0x80 {
            guard b0 >= 97 && b0 <= 122 else { return false } // 'a'...'z'
            let tokEnd = scanTokenEnd(base, from: lo, limit: hi)
            return tokEnd > lo && base[tokEnd - 1] == 0x3A
        }
        let tokEnd = scanTokenEnd(base, from: lo, limit: hi)
        guard tokEnd > lo && base[tokEnd - 1] == 0x3A else { return false }
        let firstChar = makeString(base, lo: lo, hi: min(tokEnd, lo + 4)).first
        return firstChar?.isLowercase == true
    }

    private static func takeStringUTF8(_ base: UnsafePointer<UInt8>, lo: Int, hi: Int) -> (value: String, restLo: Int)? {
        guard lo < hi && base[lo] == 0x22 else { return nil }
        var i = lo + 1
        var hasEscape = false
        while i < hi {
            let b = base[i]
            if b == 0x5C {
                hasEscape = true
                i += 2
                if i > hi { return nil }
                continue
            }
            if b == 0x22 {
                let value: String
                if !hasEscape {
                    value = makeString(base, lo: lo + 1, hi: i)
                } else {
                    var buf: [UInt8] = []
                    buf.reserveCapacity(i - (lo + 1))
                    var j = lo + 1
                    while j < i {
                        let c = base[j]
                        if c == 0x5C && j + 1 < i {
                            let next = base[j + 1]
                            switch next {
                            case 110: buf.append(10) // \n
                            case 116: buf.append(9)  // \t
                            case 114: buf.append(13) // \r
                            default: buf.append(next)
                            }
                            j += 2
                        } else {
                            buf.append(c)
                            j += 1
                        }
                    }
                    value = String(decoding: buf, as: UTF8.self)
                }
                let nextLo = skipWhitespace(base, from: i + 1, limit: hi)
                return (value, nextLo)
            }
            i += 1
        }
        return nil
    }

    private static func transactionHeaderUTF8(
        _ base: UnsafePointer<UInt8>,
        lo: Int,
        hi: Int,
        payees: inout ByteInterner
    ) -> (payee: String, narration: String, tags: [String])? {
        var pos = lo
        var s0: String? = nil
        var s1: String? = nil
        var count = 0
        while pos < hi && base[pos] == 0x22 {
            // Intern first string (which becomes payee when there are 2 strings) if unescaped.
            if count == 0 {
                guard let token = takeStringInternedUTF8(base, lo: pos, hi: hi, interner: &payees) else { return nil }
                s0 = token.value
                count = 1
                pos = token.restLo
            } else if count == 1 {
                guard let token = takeStringUTF8(base, lo: pos, hi: hi) else { return nil }
                s1 = token.value
                count = 2
                pos = token.restLo
            } else {
                return nil
            }
        }
        var tags: [String] = []
        while pos < hi {
            let tokEnd = scanTokenEnd(base, from: pos, limit: hi)
            let tokLen = tokEnd - pos
            let first = base[pos]
            guard tokLen > 1 && (first == 35 || first == 94) else { return nil } // '#' or '^'
            tags.append(makeString(base, lo: pos, hi: tokEnd))
            pos = skipWhitespace(base, from: tokEnd, limit: hi)
        }
        if count == 2 { return (s0!, s1!, tags) }
        if count == 1 { return ("", s0!, tags) }
        return ("", "", tags)
    }

    private static func takeStringInternedUTF8(
        _ base: UnsafePointer<UInt8>,
        lo: Int,
        hi: Int,
        interner: inout ByteInterner
    ) -> (value: String, restLo: Int)? {
        guard lo < hi && base[lo] == 0x22 else { return nil }
        var i = lo + 1
        while i < hi {
            let b = base[i]
            if b == 0x5C {
                return takeStringUTF8(base, lo: lo, hi: hi)
            }
            if b == 0x22 {
                let value = interner.internUnchecked(base, start: lo + 1, count: i - (lo + 1))
                let nextLo = skipWhitespace(base, from: i + 1, limit: hi)
                return (value, nextLo)
            }
            i += 1
        }
        return nil
    }

    /// Pure per-transaction exact zero-sum balance check for uncosted transactions with explicit amounts.
    /// Runs in parallel during parsing so Booking can skip already-balanced transactions in O(1).
    @inline(__always)
    private static func checkFastExactBalance(_ postings: [LedgerPosting]) -> Bool {
        postings.withUnsafeBufferPointer { buf -> Bool in
            let count = buf.count
            guard count >= 2 else { return count == 0 }
            if count == 2 {
                if buf[0].price == nil && buf[1].price == nil, let u0 = buf[0].units, let u1 = buf[1].units {
                    if u0.currency == u1.currency && LedgerMath.areFastOpposites(u0.number, u1.number) {
                        return true
                    }
                }
            }
            var c0 = ""
            var s0 = FastDecimalSum()
            var has0 = false
            var c1 = ""
            var s1 = FastDecimalSum()
            var has1 = false
            for i in 0 ..< count {
                guard let units = buf[i].units else { return false }
                let wCur: String
                let wNum: Decimal
                if let price = buf[i].price {
                    wCur = price.currency
                    wNum = buf[i].totalPrice ? (units.number < 0 ? -price.number : price.number) : (units.number * price.number)
                } else {
                    wCur = units.currency
                    wNum = units.number
                }
                if !has0 {
                    c0 = wCur
                    s0.add(wNum)
                    has0 = true
                } else if wCur == c0 {
                    s0.add(wNum)
                } else if !has1 {
                    c1 = wCur
                    s1.add(wNum)
                    has1 = true
                } else if wCur == c1 {
                    s1.add(wNum)
                } else {
                    return false
                }
            }
            return s0.isExactZero && (!has1 || s1.isExactZero)
        }
    }

    private struct ParsedPostingResult {
        var posting: LedgerPosting
        var accountSlot: Int
        var needsAccountRegistration: Bool
    }

    private static func parsePostingUTF8(
        _ bytes: UnsafeBufferPointer<UInt8>,
        base: UnsafePointer<UInt8>,
        lo: Int,
        hi: Int,
        accounts: inout ByteInterner,
        currencies: inout ByteInterner
    ) -> ParsedPostingResult? {
        var tokStart = lo
        var tokEnd = scanTokenEnd(base, from: tokStart, limit: hi)
        if tokEnd - tokStart == 1 && isFlagByte(base[tokStart]) {
            let nextStart = skipWhitespace(base, from: tokEnd, limit: hi)
            if nextStart < hi {
                tokStart = nextStart
                tokEnd = scanTokenEnd(base, from: tokStart, limit: hi)
            }
        }
        guard let (account, slot, needsReg) = accounts.internWithSlot(base, start: tokStart, count: tokEnd - tokStart, validate: {
            validAccountSlice(base, start: tokStart, count: tokEnd - tokStart)
        }) else { return nil }

        var posting = LedgerPosting(account: account)
        let restLo = skipWhitespace(base, from: tokEnd, limit: hi)
        guard restLo < hi else {
            return ParsedPostingResult(posting: posting, accountSlot: slot, needsAccountRegistration: needsReg)
        }

        // Find first '{' (123) or '@' (64)
        var annotStart = hi
        var scan = restLo
        while scan < hi {
            let b = base[scan]
            if b == 123 || b == 64 {
                annotStart = scan
                break
            }
            scan += 1
        }

        let (amtLo, amtHi) = trimBounds(base, lo: restLo, hi: annotStart)
        if let (units, places) = measuredMoneyUTF8(bytes, base: base, lo: amtLo, hi: amtHi, currencies: &currencies) {
            posting.units = units
            posting.unitPlaces = places
        } else if let hint = currencies.intern(base, start: amtLo, count: amtHi - amtLo, validate: {
            validCurrencyUTF8(base, start: amtLo, count: amtHi - amtLo)
        }) {
            posting.currencyHint = hint
        } else {
            return nil
        }

        if annotStart == hi {
            return ParsedPostingResult(posting: posting, accountSlot: slot, needsAccountRegistration: needsReg)
        }
        if posting.units == nil { return nil }

        posting.annotation = makeString(base, lo: annotStart, hi: hi)
        var aLo = annotStart
        let aHi = hi

        if aLo < aHi && base[aLo] == 123 { // '{'
            let total = (aLo + 1 < aHi && base[aLo + 1] == 123)
            guard let endBrace = outsideQuotesUTF8(base, lo: aLo, hi: aHi, delimiter: 125) else { return nil } // '}'
            if total {
                guard endBrace + 1 < aHi && base[endBrace + 1] == 125 else { return nil }
            }
            let (bodyLo, bodyHi) = trimBounds(base, lo: aLo + (total ? 2 : 1), hi: endBrace)
            guard let cost = parseCostUTF8(bytes, base: base, lo: bodyLo, hi: bodyHi, total: total, currencies: &currencies) else {
                return nil
            }
            posting.cost = cost
            aLo = skipWhitespace(base, from: endBrace + (total ? 2 : 1), limit: aHi)
        }

        if aLo < aHi && base[aLo] == 64 { // '@'
            let total = (aLo + 1 < aHi && base[aLo + 1] == 64)
            let (priceLo, priceHi) = trimBounds(base, lo: aLo + (total ? 2 : 1), hi: aHi)
            guard let price = measuredMoneyUTF8(bytes, base: base, lo: priceLo, hi: priceHi, currencies: &currencies)?.0,
                  price.number >= 0 else { return nil }
            posting.price = price
            posting.totalPrice = total
        } else if aLo < aHi {
            return nil
        }

        return ParsedPostingResult(posting: posting, accountSlot: slot, needsAccountRegistration: needsReg)
    }

    private static func parseCostUTF8(
        _ bytes: UnsafeBufferPointer<UInt8>,
        base: UnsafePointer<UInt8>,
        lo: Int,
        hi: Int,
        total: Bool,
        currencies: inout ByteInterner
    ) -> LedgerCostSpec? {
        var cost = LedgerCostSpec()
        var pos = lo
        while pos < hi {
            let sep = outsideQuotesUTF8(base, lo: pos, hi: hi, delimiter: 44, ignoreNumericComma: true) ?? hi // ','
            let (pLo, pHi) = trimBounds(base, lo: pos, hi: sep)
            pos = (sep == hi) ? hi : skipWhitespace(base, from: sep + 1, limit: hi)
            let pLen = pHi - pLo
            if pLen == 1 && base[pLo] == 42 { // '*'
                cost.merge = true
            } else if pLen == 10 && cost.date == nil, let date = LedgerDates.parseUTF8(bytes, start: pLo, count: 10) {
                cost.date = date
            } else if pLo < pHi && base[pLo] == 34 && cost.label == nil,
                      let label = takeStringUTF8(base, lo: pLo, hi: pHi), label.restLo >= pHi {
                cost.label = label.value
            } else if cost.currency == nil,
                      let cur = currencies.intern(base, start: pLo, count: pLen, validate: {
                          validCurrencyUTF8(base, start: pLo, count: pLen)
                      }) {
                cost.currency = cur
            } else if cost.currency == nil {
                if !total, let hashPos = findByte(base, byte: 35, lo: pLo, hi: pHi) { // '#'
                    let (subLo, subHi) = trimBounds(base, lo: hashPos + 1, hi: pHi)
                    guard let subtotal = measuredMoneyUTF8(bytes, base: base, lo: subLo, hi: subHi, currencies: &currencies)?.0 else {
                        return nil
                    }
                    let (perLo, perHi) = trimBounds(base, lo: pLo, hi: hashPos)
                    if perLo < perHi {
                        guard let perVal = measuredDecimalUTF8(bytes, base: base, lo: perLo, hi: perHi)?.number else { return nil }
                        cost.per = perVal
                    } else {
                        cost.per = nil
                    }
                    cost.total = subtotal.number
                    cost.currency = subtotal.currency
                } else if let amount = measuredMoneyUTF8(bytes, base: base, lo: pLo, hi: pHi, currencies: &currencies)?.0 {
                    cost.per = total ? nil : amount.number
                    cost.total = total ? amount.number : nil
                    cost.currency = amount.currency
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        return cost
    }

    @inline(__always)
    private static func measuredMoneyUTF8(
        _ bytes: UnsafeBufferPointer<UInt8>,
        base: UnsafePointer<UInt8>,
        lo: Int,
        hi: Int,
        currencies: inout ByteInterner
    ) -> (LedgerAmount, Int)? {
        guard lo < hi else { return nil }
        // Find last whitespace in lo..<hi
        var split = hi - 1
        while split >= lo {
            let b = base[split]
            if b == 0x20 || b == 0x09 { break }
            if b == 0xA0 && split > lo && base[split - 1] == 0xC2 { split -= 1; break }
            split -= 1
        }
        guard split >= lo else { return nil }
        let curLo = (base[split] == 0xC2) ? split + 2 : split + 1
        guard curLo < hi,
              let currency = currencies.intern(base, start: curLo, count: hi - curLo, validate: {
                  validCurrencyUTF8(base, start: curLo, count: hi - curLo)
              }) else { return nil }
        let (numLo, numHi) = trimBounds(base, lo: lo, hi: split)
        guard let value = measuredDecimalUTF8(bytes, base: base, lo: numLo, hi: numHi) else { return nil }
        return (.init(number: value.number, currency: currency), value.places)
    }

    // MARK: - Fast Exact ASCII Decimal & Expressions

    private struct MeasuredDecimal {
        var number: Decimal
        var places: Int
    }

    @inline(__always)
    private static func makeCompactDecimal(mantissa: UInt64, places: Int, negative: Bool) -> Decimal? {
        LedgerMath.makeCompactDecimal(mantissa: mantissa, places: places, negative: negative)
    }

    @inline(__always)
    private static func measuredDecimalUTF8(
        _ bytes: UnsafeBufferPointer<UInt8>,
        base: UnsafePointer<UInt8>,
        lo: Int,
        hi: Int
    ) -> MeasuredDecimal? {
        let (a, b) = trimBounds(base, lo: lo, hi: hi)
        guard a < b else { return nil }

        // Fast path: plain signed/unsigned decimal literal (handles 99.9%+ of ledger numbers with zero allocations).
        var i = a
        var negative = false
        let b0 = base[i]
        if b0 == 45 { // '-'
            negative = true
            i += 1
        } else if b0 == 43 { // '+'
            i += 1
        }

        if i < b {
            let first = base[i]
            if (first >= 48 && first <= 57) || first == 46 {
                let numStart = i
                var mantissa: UInt64 = 0
                var sigDigits = 0
                var places = 0
                var seenDot = false
                var seenComma = false
                var groupDigits = 0
                var intDigits = 0
                var plainOK = true

                while i < b {
                    let c = base[i]
                    if c >= 48 && c <= 57 {
                        let d = UInt64(c - 48)
                        if seenDot {
                            places += 1
                        } else {
                            intDigits += 1
                            groupDigits += 1
                        }
                        if mantissa != 0 || d != 0 {
                            sigDigits += 1
                            if sigDigits <= 18 {
                                mantissa = mantissa &* 10 &+ d
                            }
                        }
                        i += 1
                    } else if c == 46 { // '.'
                        if seenDot { plainOK = false; break }
                        if seenComma && groupDigits != 3 { plainOK = false; break }
                        seenDot = true
                        i += 1
                    } else if c == 44 { // ','
                        if seenDot { plainOK = false; break }
                        if !seenComma {
                            if groupDigits < 1 || groupDigits > 3 { plainOK = false; break }
                            seenComma = true
                        } else if groupDigits != 3 {
                            plainOK = false; break
                        }
                        groupDigits = 0
                        i += 1
                    } else {
                        plainOK = false
                        break
                    }
                }

                if plainOK && i == b {
                    if seenComma && !seenDot && groupDigits != 3 { return nil }
                    if intDigits == 0 && places == 0 { return nil }
                    if sigDigits <= 18, let num = makeCompactDecimal(mantissa: mantissa, places: places, negative: negative) {
                        return MeasuredDecimal(number: num, places: places)
                    }
                    // > 18 significant digits: fallback to Foundation Decimal with static POSIX locale.
                    let raw = makeString(base, lo: numStart, hi: b)
                    let cleaned = seenComma ? raw.replacingOccurrences(of: ",", with: "") : raw
                    guard var num = Decimal(string: cleaned, locale: posixLocale), !num.isNaN else { return nil }
                    if negative && num != 0 { num = -num }
                    return MeasuredDecimal(number: num, places: places)
                }
            }
        }

        // General arithmetic expression fallback (e.g. `-(3.50 + 1) * 2`, `(12.50 + 2) * 2`).
        var expr = ByteExpression(base: base, pos: a, end: b)
        guard let value = expr.sum(), !value.number.isNaN else { return nil }
        let rem = skipWhitespace(base, from: expr.pos, limit: b)
        guard rem == b else { return nil }
        return value
    }

    private struct ByteExpression {
        let base: UnsafePointer<UInt8>
        var pos: Int
        let end: Int
        var depth = 0

        mutating func sum() -> MeasuredDecimal? {
            guard var value = product() else { return nil }
            while let op = take(43, 45) { // '+' or '-'
                guard let next = product() else { return nil }
                value.number = (op == 43) ? (value.number + next.number) : (value.number - next.number)
                value.places = max(value.places, next.places)
            }
            return value
        }

        mutating func product() -> MeasuredDecimal? {
            guard var value = atom() else { return nil }
            while let op = take(42, 47) { // '*' or '/'
                guard let next = atom(), op != 47 || next.number != 0 else { return nil }
                if op == 42 {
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
            if let sign = take(43, 45) {
                guard var value = atom() else { return nil }
                if sign == 45 { value.number = -value.number }
                return value
            }
            if take(40) { // '('
                guard let value = sum(), take(41) else { return nil } // ')'
                return value
            }
            pos = Beancount.skipWhitespace(base, from: pos, limit: end)
            return scanNumberToken()
        }

        private mutating func scanNumberToken() -> MeasuredDecimal? {
            guard pos < end else { return nil }
            let start = pos
            var i = pos
            var mantissa: UInt64 = 0
            var sigDigits = 0
            var places = 0
            var seenComma = false

            if base[i] == 46 { // leading '.' -> must have at least one digit
                i += 1
                while i < end && base[i] >= 48 && base[i] <= 57 {
                    let d = UInt64(base[i] - 48)
                    places += 1
                    if mantissa != 0 || d != 0 {
                        sigDigits += 1
                        if sigDigits <= 18 { mantissa = mantissa &* 10 &+ d }
                    }
                    i += 1
                }
                guard places > 0 else { return nil }
            } else if base[i] >= 48 && base[i] <= 57 {
                // Match either [0-9]{1,3}(?:,[0-9]{3})+ or [0-9]+
                var dCount = 0
                while i < end && base[i] >= 48 && base[i] <= 57 {
                    let d = UInt64(base[i] - 48)
                    dCount += 1
                    if mantissa != 0 || d != 0 {
                        sigDigits += 1
                        if sigDigits <= 18 { mantissa = mantissa &* 10 &+ d }
                    }
                    i += 1
                }
                if dCount <= 3 && i < end && base[i] == 44 {
                    // Check for one or more ",ddd" groups
                    while i + 3 < end && base[i] == 44
                        && base[i + 1] >= 48 && base[i + 1] <= 57
                        && base[i + 2] >= 48 && base[i + 2] <= 57
                        && base[i + 3] >= 48 && base[i + 3] <= 57 {
                        seenComma = true
                        for k in 1...3 {
                            let d = UInt64(base[i + k] - 48)
                            if mantissa != 0 || d != 0 {
                                sigDigits += 1
                                if sigDigits <= 18 { mantissa = mantissa &* 10 &+ d }
                            }
                        }
                        i += 4
                    }
                }
                if i < end && base[i] == 46 {
                    i += 1
                    while i < end && base[i] >= 48 && base[i] <= 57 {
                        let d = UInt64(base[i] - 48)
                        places += 1
                        if mantissa != 0 || d != 0 {
                            sigDigits += 1
                            if sigDigits <= 18 { mantissa = mantissa &* 10 &+ d }
                        }
                        i += 1
                    }
                }
            } else {
                return nil
            }

            pos = i
            if sigDigits <= 18, let num = Beancount.makeCompactDecimal(mantissa: mantissa, places: places, negative: false) {
                return MeasuredDecimal(number: num, places: places)
            }
            let raw = Beancount.makeString(base, lo: start, hi: i)
            let cleaned = seenComma ? raw.replacingOccurrences(of: ",", with: "") : raw
            guard let num = Decimal(string: cleaned, locale: Beancount.posixLocale), !num.isNaN else { return nil }
            return MeasuredDecimal(number: num, places: places)
        }

        @inline(__always)
        private mutating func take(_ a: UInt8, _ b: UInt8) -> UInt8? {
            pos = Beancount.skipWhitespace(base, from: pos, limit: end)
            guard pos < end else { return nil }
            let c = base[pos]
            if c == a || c == b {
                pos += 1
                return c
            }
            return nil
        }

        @inline(__always)
        private mutating func take(_ expected: UInt8) -> Bool {
            pos = Beancount.skipWhitespace(base, from: pos, limit: end)
            guard pos < end && base[pos] == expected else { return false }
            pos += 1
            return true
        }
    }

    // MARK: - Options, Custom Directives, and Helpers

    private static func followingMetadataUTF8(base: UnsafePointer<UInt8>, cursor: LineCursor) -> [String: String] {
        var scan = cursor
        var output: [String: String] = [:]
        while let line = scan.next() {
            guard isIndented(base, lo: line.start, hi: line.textEnd) else { break }
            let (lo, hi) = cleanBounds(base, lo: line.start, hi: line.textEnd)
            if lo < hi && isMetadataUTF8(base, lo: lo, hi: hi),
               let colon = findByte(base, byte: 0x3A, lo: lo, hi: hi) {
                let key = makeString(base, lo: lo, hi: colon)
                let (vLo, vHi) = trimBounds(base, lo: colon + 1, hi: hi)
                output[key] = makeString(base, lo: vLo, hi: vHi)
            }
        }
        return output
    }

    private static func money(_ text: String) -> LedgerAmount? {
        var copy = text
        return copy.withUTF8 { bytes -> LedgerAmount? in
            guard let base = bytes.baseAddress else { return nil }
            var currencies = ByteInterner(capacity: 8)
            let (lo, hi) = trimBounds(base, lo: 0, hi: bytes.count)
            return measuredMoneyUTF8(bytes, base: base, lo: lo, hi: hi, currencies: &currencies)?.0
        }
    }

    private static func measuredDecimal(_ text: String) -> MeasuredDecimal? {
        var copy = text
        return copy.withUTF8 { bytes -> MeasuredDecimal? in
            guard let base = bytes.baseAddress else { return nil }
            return measuredDecimalUTF8(bytes, base: base, lo: 0, hi: bytes.count)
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

    private static func takeString(_ text: String) -> (value: String, rest: String)? {
        var copy = text
        return copy.withUTF8 { bytes -> (String, String)? in
            guard let base = bytes.baseAddress else { return nil }
            let (lo, hi) = trimBounds(base, lo: 0, hi: bytes.count)
            guard let token = takeStringUTF8(base, lo: lo, hi: hi) else { return nil }
            let (rLo, rHi) = trimBounds(base, lo: token.restLo, hi: hi)
            return (token.value, makeString(base, lo: rLo, hi: rHi))
        }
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
