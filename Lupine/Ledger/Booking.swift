import Foundation

enum LedgerBooking {
    private static let epsilonScale = Decimal(sign: .plus, exponent: -27, significand: 1)
    private static let unitQuanta: [Decimal] = (0 ... 12).map { Decimal(sign: .plus, exponent: -$0, significand: 1) }

    @inline(__always)
    private static func unitQuantum(places: Int) -> Decimal {
        places < unitQuanta.count ? unitQuanta[places] : Decimal(sign: .plus, exponent: -places, significand: 1)
    }

    private struct Lot {
        var units: LedgerAmount
        var cost: LedgerLotCost
    }

    private struct LotKey: Hashable {
        let account: String
        let currency: String
    }

    private struct LotBucket {
        var lots: [Lot] = []
        var posCount = 0
        var negCount = 0

        @inline(__always)
        func hasOppositeSign(to number: Decimal) -> Bool {
            if number < 0 { return posCount > 0 }
            if number > 0 { return negCount > 0 }
            return false
        }

        mutating func augment(_ units: LedgerAmount, cost: LedgerLotCost) {
            for i in 0 ..< lots.count {
                if lots[i].cost == cost {
                    let wasPos = lots[i].units.number > 0
                    let wasNeg = lots[i].units.number < 0
                    lots[i].units.number += units.number
                    let now = lots[i].units.number
                    if now == 0 {
                        if wasPos { posCount -= 1 } else if wasNeg { negCount -= 1 }
                        lots.remove(at: i)
                    } else {
                        let isPos = now > 0
                        let isNeg = now < 0
                        if wasPos != isPos { posCount += isPos ? 1 : -1 }
                        if wasNeg != isNeg { negCount += isNeg ? 1 : -1 }
                    }
                    return
                }
            }
            lots.append(.init(units: units, cost: cost))
            if units.number > 0 { posCount += 1 }
            else if units.number < 0 { negCount += 1 }
        }
    }

    static func finish(_ document: inout LedgerDocument, checks: [LedgerCheck], method: String? = nil) {
        let txCount = document.transactions.count
        if txCount > 1 {
            let alreadySorted = document.transactions.withUnsafeBufferPointer { buf -> Bool in
                var prevDate = buf[0].date
                var prevLine = buf[0].source?.line ?? 0
                for i in 1 ..< txCount {
                    let d = buf[i].date
                    let l = buf[i].source?.line ?? 0
                    if d < prevDate || (d == prevDate && l < prevLine) {
                        return false
                    }
                    prevDate = d
                    prevLine = l
                }
                return true
            }
            if !alreadySorted {
                var order: [(date: Date, line: Int, offset: Int)] = []
                order.reserveCapacity(txCount)
                document.transactions.withUnsafeBufferPointer { buf in
                    for i in 0 ..< txCount {
                        order.append((buf[i].date, buf[i].source?.line ?? 0, i))
                    }
                }
                order.sort { ($0.date, $0.line, $0.offset) < ($1.date, $1.line, $1.offset) }
                let original = document.transactions
                var reordered: [LedgerTransaction] = []
                reordered.reserveCapacity(txCount)
                for item in order { reordered.append(original[item.offset]) }
                document.transactions = reordered
            }
        }

        var inventories: [LotKey: LotBucket] = [:]
        inventories.reserveCapacity(128)
        let bookingOptions = document.booking
        let fallbackTolerance = bookingOptions.tolerance["*"] ?? 0
        var writeIndex = 0

        for readIndex in 0 ..< txCount {
            if document.transactions[readIndex].prebalanced {
                if writeIndex != readIndex {
                    document.transactions[writeIndex] = document.transactions[readIndex]
                }
                writeIndex += 1
                continue
            }

            var hasCost = false
            var hasMissing = false
            document.transactions[readIndex].postings.withUnsafeBufferPointer { posts in
                for p in 0 ..< posts.count {
                    if posts[p].cost != nil { hasCost = true }
                    if posts[p].units == nil { hasMissing = true }
                }
            }

            if !hasCost && !hasMissing {
                if isExactlyBalanced(document.transactions[readIndex]) {
                    if writeIndex != readIndex {
                        document.transactions[writeIndex] = document.transactions[readIndex]
                    }
                    writeIndex += 1
                    continue
                }
                let tx = document.transactions[readIndex]
                let tolerance = tolerances(tx, options: bookingOptions)
                let residual = imbalance(tx, tolerances: tolerance, fallback: fallbackTolerance)
                if !residual.isEmpty {
                    notice(&document, tx, "Transaction does not balance: \(residual.map(\.source).joined(separator: ", ")).")
                }
                if writeIndex != readIndex {
                    document.transactions[writeIndex] = tx
                }
                writeIndex += 1
                continue
            }

            var tx = document.transactions[readIndex]
            var changes: [LotKey: LotBucket] = [:]
            var hasReduction = false
            var omitted = false
            // Reductions may consume only lots from before this transaction. In particular, an
            // augmentation on another line of a split cannot be matched by the reduction.
            if hasCost {
                for i in tx.postings.indices {
                    var posting = tx.postings[i]
                    guard let units = posting.units, let cost = posting.cost else { continue }
                    let key = LotKey(account: posting.account, currency: units.currency)
                    let booking = document.accounts[posting.account]?.booking ?? method ?? bookingOptions.method
                    let isReduction: Bool
                    if booking == "NONE" {
                        isReduction = false
                    } else if let pending = changes[key] {
                        isReduction = pending.hasOppositeSign(to: units.number)
                    } else if let existing = inventories[key] {
                        isReduction = existing.hasOppositeSign(to: units.number)
                    } else {
                        isReduction = false
                    }

                    if isReduction {
                        var bucket = changes[key] ?? inventories[key] ?? LotBucket()
                        guard let positions = book(units, cost, method: booking, bucket: &bucket) else {
                            notice(&document, tx, "Could not book lots for \(posting.account) (\(booking)); transaction omitted.")
                            omitted = true
                            break
                        }
                        changes[key] = bucket
                        hasReduction = true
                        posting.costedPositions = positions
                        posting.reducesLot = true
                    } else if let rate = cost.rate(for: units) {
                        guard !cost.merge, units.number != 0, rate.number >= 0 else {
                            notice(&document, tx, "Invalid lot augmentation for \(posting.account); transaction omitted.")
                            omitted = true
                            break
                        }
                        posting.costedPositions = [.init(units: units, cost: .init(rate: rate, date: cost.date ?? tx.date, label: cost.label))]
                    }
                    tx.postings[i] = posting
                }
            }
            if omitted { continue }

            let needsBalance = hasMissing || (hasCost && tx.postings.contains { !$0.isResolved })
            var computedTolerance: [String: Decimal]? = nil
            var resolvedSingleBare = false
            if needsBalance {
                if balanceFastSingleBare(&tx, options: bookingOptions, fallback: fallbackTolerance) {
                    resolvedSingleBare = true
                } else {
                    let tolerance = tolerances(tx, options: bookingOptions)
                    computedTolerance = tolerance
                    guard balance(&tx, tolerances: tolerance, fallback: fallbackTolerance) else {
                        notice(&document, tx, "Could not infer missing amounts; transaction omitted.")
                        continue
                    }
                }
            }

            if hasCost {
                if hasReduction {
                    for posting in tx.postings where posting.cost != nil && !posting.reducesLot {
                        for position in posting.costedPositions {
                            if let cost = position.cost {
                                let key = LotKey(account: posting.account, currency: position.units.currency)
                                var bucket = changes[key] ?? inventories[key] ?? LotBucket()
                                bucket.augment(position.units, cost: cost)
                                changes[key] = bucket
                            }
                        }
                    }
                    for (key, bucket) in changes { inventories[key] = bucket }
                } else {
                    // Pure augmentation: mutate inventories in-place with zero copy-on-write overhead.
                    for posting in tx.postings where posting.cost != nil {
                        for position in posting.costedPositions {
                            if let cost = position.cost {
                                let key = LotKey(account: posting.account, currency: position.units.currency)
                                inventories[key, default: LotBucket()].augment(position.units, cost: cost)
                            }
                        }
                    }
                }
            }

            if !resolvedSingleBare && !isBalancedFast(tx, options: bookingOptions, fallback: fallbackTolerance, precomputedTolerances: computedTolerance) {
                let tolerance = computedTolerance ?? tolerances(tx, options: bookingOptions)
                let residual = imbalance(tx, tolerances: tolerance, fallback: fallbackTolerance)
                if !residual.isEmpty {
                    notice(&document, tx, "Transaction does not balance: \(residual.map(\.source).joined(separator: ", ")).")
                }
            }
            document.transactions[writeIndex] = tx
            writeIndex += 1
        }
        if writeIndex < txCount {
            document.transactions.removeSubrange(writeIndex ..< txCount)
        }
        if !checks.isEmpty { applyChecks(checks, to: &document) }
        if document.booking.implicitPrices { addImplicitPrices(to: &document) }
        if !document.booking.autoOpenParents.isEmpty { openSubaccounts(in: &document) }
        document.priceIndex = LedgerPriceIndex(prices: document.prices)
    }

    /// Fast 1-pass check for both exact-zero transactions and single-currency rounding dust
    /// (e.g. total-cost `{{...}}` divisions) without allocating tolerance/imbalance dictionaries.
    @inline(__always)
    private static func isBalancedFast(
        _ tx: LedgerTransaction,
        options: LedgerBookingOptions,
        fallback: Decimal,
        precomputedTolerances: [String: Decimal]?
    ) -> Bool {
        tx.postings.withUnsafeBufferPointer { posts -> Bool in
            var c0 = ""
            var s0 = FastDecimalSum()
            var mag0: Decimal = 0
            var has0 = false
            var c1 = ""
            var s1 = FastDecimalSum()
            var has1 = false
            var overflow = false

            for i in 0 ..< posts.count {
                posts[i].forEachWeight { weight in
                    if overflow { return }
                    if !has0 {
                        c0 = weight.currency
                        s0.add(weight.number)
                        mag0 = abs(weight.number)
                        has0 = true
                    } else if weight.currency == c0 {
                        s0.add(weight.number)
                        let a = abs(weight.number)
                        if a > mag0 { mag0 = a }
                    } else if !has1 {
                        c1 = weight.currency
                        s1.add(weight.number)
                        has1 = true
                    } else if weight.currency == c1 {
                        s1.add(weight.number)
                    } else {
                        overflow = true
                    }
                }
                if overflow { return false }
            }
            if s0.isExactZero && (!has1 || s1.isExactZero) { return true }
            if has1 { return false }

            // Single-currency non-zero residual (very common for {{total}} cost rounding at ~1e-26):
            // check against scalar tolerance + 1e-27 * mag0 without allocating any dictionaries.
            let resid = abs(s0.decimalValue)
            let epsilon = mag0 * epsilonScale
            if resid <= epsilon { return true }
            let tol: Decimal
            if let precomputedTolerances {
                tol = precomputedTolerances[c0] ?? fallback
            } else if !options.inferToleranceFromCost {
                var t = options.tolerance[c0] ?? fallback
                for i in 0 ..< posts.count {
                    guard let code = posts[i].units?.currency, code == c0,
                          let places = posts[i].unitPlaces, places > 0 else { continue }
                    let candidate = unitQuantum(places: places) * options.toleranceMultiplier
                    if candidate > t { t = candidate }
                }
                tol = t
            } else {
                return false
            }
            return resid <= tol
        }
    }

    @inline(__always)
    private static func isExactlyBalanced(_ tx: LedgerTransaction) -> Bool {
        tx.postings.withUnsafeBufferPointer { posts -> Bool in
            var c0 = ""
            var s0 = FastDecimalSum()
            var has0 = false
            var c1 = ""
            var s1 = FastDecimalSum()
            var has1 = false
            var overflow = false

            for i in 0 ..< posts.count {
                posts[i].forEachWeight { weight in
                    if overflow { return }
                    if !has0 {
                        c0 = weight.currency
                        s0.add(weight.number)
                        has0 = true
                    } else if weight.currency == c0 {
                        s0.add(weight.number)
                    } else if !has1 {
                        c1 = weight.currency
                        s1.add(weight.number)
                        has1 = true
                    } else if weight.currency == c1 {
                        s1.add(weight.number)
                    } else {
                        overflow = true
                    }
                }
                if overflow { return false }
            }
            return s0.isExactZero && (!has1 || s1.isExactZero)
        }
    }

    private static func oppositeSigns(_ a: Decimal, _ b: Decimal) -> Bool {
        (a > 0 && b < 0) || (a < 0 && b > 0)
    }

    private static func book(_ units: LedgerAmount, _ spec: LedgerCostSpec, method: String, bucket: inout LotBucket) -> [LedgerPosition]? {
        guard !spec.merge, method != "AVERAGE", units.number != 0 else { return nil }
        let rate = spec.rate(for: units)
        var candidates: [Int] = []
        candidates.reserveCapacity(min(bucket.lots.count, 16))
        for i in 0 ..< bucket.lots.count {
            let lotUnits = bucket.lots[i].units
            guard oppositeSigns(lotUnits.number, units.number) else { continue }
            let lot = bucket.lots[i].cost
            if (rate == nil || rate == lot.rate) && (spec.currency == nil || spec.currency == lot.rate.currency)
                && (spec.date == nil || spec.date == lot.date) && (spec.label == nil || spec.label == lot.label) {
                candidates.append(i)
            }
        }
        guard !candidates.isEmpty else { return nil }
        if spec.currency == nil, candidates.count > 1 {
            let firstCur = bucket.lots[candidates[0]].cost.rate.currency
            for idx in candidates.dropFirst() where bucket.lots[idx].cost.rate.currency != firstCur {
                return nil
            }
        }
        let quantity = abs(units.number)
        switch method {
        case "FIFO":
            if candidates.count > 1 {
                candidates.sort { (bucket.lots[$0].cost.date, $0) < (bucket.lots[$1].cost.date, $1) }
            }
        case "LIFO":
            if candidates.count > 1 {
                candidates.sort { (bucket.lots[$0].cost.date, $0) > (bucket.lots[$1].cost.date, $1) }
            }
        case "HIFO":
            if candidates.count > 1 {
                candidates.sort { bucket.lots[$0].cost.rate.number > bucket.lots[$1].cost.rate.number }
            }
        case "STRICT_WITH_SIZE", "STRICT":
            let available = candidates.reduce(Decimal.zero) { $0 + abs(bucket.lots[$1].units.number) }
            if candidates.count > 1 && available != quantity {
                let exact = candidates.filter { abs(bucket.lots[$0].units.number) == quantity }
                guard method == "STRICT_WITH_SIZE", exact.count == 1 else { return nil }
                candidates = exact
            }
        default: return nil
        }
        var remaining = units.number
        var positions: [LedgerPosition] = []
        positions.reserveCapacity(min(candidates.count, 4))
        var anyZeroed = false
        for i in candidates where remaining != 0 {
            let lotNum = bucket.lots[i].units.number
            let size = min(abs(remaining), abs(lotNum)) * (remaining < 0 ? -1 : 1)
            var part = units
            part.number = size
            positions.append(.init(units: part, cost: bucket.lots[i].cost))
            let wasPos = lotNum > 0
            let wasNeg = lotNum < 0
            let updated = lotNum + size
            bucket.lots[i].units.number = updated
            if updated == 0 {
                if wasPos { bucket.posCount -= 1 } else if wasNeg { bucket.negCount -= 1 }
                anyZeroed = true
            }
            remaining -= size
        }
        guard remaining == 0 else { return nil }
        if anyZeroed {
            bucket.lots.removeAll { $0.units.number == 0 }
        }
        return positions
    }

    /// Zero-allocation fast path for the common case of a single bare omitted posting resolving one currency.
    private static func balanceFastSingleBare(_ tx: inout LedgerTransaction, options: LedgerBookingOptions, fallback: Decimal) -> Bool {
        var bareIndex = -1
        var c0 = ""
        var s0 = FastDecimalSum()
        var has0 = false
        var multiCurrency = false

        let ok = tx.postings.withUnsafeBufferPointer { posts -> Bool in
            for i in 0 ..< posts.count {
                if !posts[i].isResolved {
                    // Only handle a single bare posting (no units, no cost, no currencyHint).
                    if bareIndex != -1 || posts[i].units != nil || posts[i].cost != nil || posts[i].currencyHint != nil {
                        return false
                    }
                    bareIndex = i
                    continue
                }
                posts[i].forEachWeight { weight in
                    if multiCurrency { return }
                    if !has0 {
                        c0 = weight.currency
                        s0.add(weight.number)
                        has0 = true
                    } else if weight.currency == c0 {
                        s0.add(weight.number)
                    } else {
                        multiCurrency = true
                    }
                }
                if multiCurrency { return false }
            }
            return bareIndex != -1 && has0
        }
        guard ok else { return false }
        let residual = s0.decimalValue
        guard residual != 0 else { return false }

        // Compute tolerance for c0 only (without allocating a dictionary).
        var tol = options.tolerance[c0] ?? fallback
        if !options.inferToleranceFromCost {
            tx.postings.withUnsafeBufferPointer { posts in
                for i in 0 ..< posts.count {
                    guard let code = posts[i].units?.currency, code == c0,
                          let places = posts[i].unitPlaces, places > 0 else { continue }
                    let t = unitQuantum(places: places) * options.toleranceMultiplier
                    if t > tol { tol = t }
                }
            }
        } else {
            tol = tolerances(tx, options: options)[c0] ?? fallback
        }

        var number = -residual
        let quantum = tol * 2
        if quantum > 0, quantum * Decimal(sign: .plus, exponent: -quantum.exponent, significand: 1) < 10_000 {
            var unrounded = number
            NSDecimalRound(&number, &unrounded, -quantum.exponent, .bankers)
        }
        tx.postings[bareIndex].units = LedgerAmount(number: number, currency: c0)
        tx.postings[bareIndex].costedPositions = []
        return true
    }

    private static func balance(_ tx: inout LedgerTransaction, tolerances: [String: Decimal], fallback: Decimal) -> Bool {
        guard tx.postings.contains(where: { !$0.isResolved }) else { return true }
        var remaining: [String: Decimal] = [:]
        for posting in tx.postings {
            posting.forEachWeight { weight in remaining[weight.currency, default: 0] += weight.number }
        }
        var claimed: Set<String> = []
        var bare: Int?
        var resolved: [Int: [LedgerPosting]] = [:]
        for i in tx.postings.indices where !tx.postings[i].isResolved {
            var post = tx.postings[i]
            if let units = post.units, let spec = post.cost {
                let unclaimed = remaining.keys.filter { !claimed.contains($0) }
                let currency = spec.currency ?? (unclaimed.count == 1 ? unclaimed.first : nil)
                guard !spec.merge, let currency, units.number != 0,
                      let residual = remaining[currency], claimed.insert(currency).inserted else { return false }
                let basis = LedgerMath.booked(-residual / units.number)
                guard basis >= 0 else { return false }
                post.costedPositions = [.init(units: units, cost: .init(rate: .init(number: basis, currency: currency), date: spec.date ?? tx.date, label: spec.label))]
                resolved[i] = [post]
            } else if let code = post.currencyHint {
                guard let residual = remaining[code], claimed.insert(code).inserted else { return false }
                resolved[i] = inferredUnits(post, currency: code, residual: residual, tolerance: tolerances[code] ?? fallback)
            } else {
                guard bare == nil else { return false }
                bare = i
            }
        }
        if let bare {
            let codes = remaining.keys.filter { !claimed.contains($0) }.sorted()
            guard !codes.isEmpty else { return false }
            resolved[bare] = codes.flatMap { inferredUnits(tx.postings[bare], currency: $0, residual: remaining[$0]!, tolerance: tolerances[$0] ?? fallback) }
        }
        tx.postings = tx.postings.enumerated().flatMap { resolved[$0.offset] ?? [$0.element] }
        return true
    }

    private static func inferredUnits(_ posting: LedgerPosting, currency: String, residual: Decimal, tolerance: Decimal) -> [LedgerPosting] {
        guard residual != 0 else { return [] }
        var number = -residual
        let quantum = tolerance * 2
        if quantum > 0, quantum * Decimal(sign: .plus, exponent: -quantum.exponent, significand: 1) < 10_000 {
            var unrounded = number
            NSDecimalRound(&number, &unrounded, -quantum.exponent, .bankers)
        }
        var post = posting
        let units = LedgerAmount(number: number, currency: currency)
        post.units = units
        post.costedPositions = []
        return [post]
    }

    private static func tolerances(_ tx: LedgerTransaction, options: LedgerBookingOptions) -> [String: Decimal] {
        var result = options.tolerance
        var byCost: [String: Decimal] = [:]
        for posting in tx.postings {
            guard let code = posting.units?.currency, let places = posting.unitPlaces, places > 0 else { continue }
            let tolerance = unitQuantum(places: places) * options.toleranceMultiplier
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

    private static func imbalance(_ tx: LedgerTransaction, tolerances: [String: Decimal], fallback: Decimal) -> [LedgerAmount] {
        var totals = LedgerTotals()
        var magnitude: [String: Decimal] = [:]
        for posting in tx.postings {
            posting.forEachWeight { weight in
                totals.add(weight)
                magnitude[weight.currency] = max(magnitude[weight.currency, default: 0], abs(weight.number))
            }
        }
        return totals.amounts(preferred: nil).filter { amount in
            let epsilon = magnitude[amount.currency, default: 0] * Decimal(sign: .plus, exponent: -27, significand: 1)
            return abs(amount.number) > max(tolerances[amount.currency] ?? fallback, epsilon)
        }
    }

    private static func addImplicitPrices(to document: inout LedgerDocument) {
        struct Key: Hashable { let date: Date; let base: String; let quote: LedgerAmount }
        var seen: Set<Key> = []
        seen.reserveCapacity(4096)
        document.transactions.withUnsafeBufferPointer { txBuf in
            for i in 0 ..< txBuf.count {
                let date = txBuf[i].date
                txBuf[i].postings.withUnsafeBufferPointer { posts in
                    for p in 0 ..< posts.count {
                        guard posts[p].price != nil || (posts[p].cost != nil && !posts[p].reducesLot),
                              let units = posts[p].units else { continue }
                        let price = posts[p].unitPrice ?? (posts[p].reducesLot ? nil : posts[p].costedPositions.first?.cost?.rate)
                        guard let price, seen.insert(.init(date: date, base: units.currency, quote: price)).inserted else { continue }
                        document.prices.append(.init(date: date, currency: units.currency, quote: price, implicit: true))
                    }
                }
            }
        }
    }

    private static func openSubaccounts(in document: inout LedgerDocument) {
        let parents = document.booking.autoOpenParents.sorted { $0.count > $1.count }
        for name in Array(document.accounts.keys) where document.accounts[name]?.opened == nil {
            if let parent = parents.first(where: { name.hasPrefix($0 + ":") }), var inherited = document.accounts[parent], inherited.opened != nil {
                inherited.name = name
                inherited.closed = document.accounts[name]?.closed
                document.accounts[name] = inherited
            }
        }
    }

    private static func notice(_ document: inout LedgerDocument, _ tx: LedgerTransaction, _ message: String) {
        if let source = tx.source {
            document.notices.append(.init(path: source.path, line: source.line, message: message))
        }
    }

    private static func applyChecks(_ checks: [LedgerCheck], to document: inout LedgerDocument) {
        struct Pad {
            var check: LedgerCheck
            var source: String
            var used: Set<String> = []
        }

        // Only track balances for accounts that are covered by at least one balance assertion
        // or pad directive, skipping unrelated accounts (typically 80%+ of all postings).
        var checkRoots: Set<String> = []
        for check in checks {
            checkRoots.insert(check.account)
            if case .pad(let source) = check.kind { checkRoots.insert(source) }
        }
        let sortedRoots = Array(checkRoots)
        let expensesPrefix = document.root(for: .expenses) + ":"
        let incomePrefix = document.root(for: .income) + ":"
        let skipExpenses = !sortedRoots.contains { $0 == document.root(for: .expenses) || $0.hasPrefix(expensesPrefix) }
        let skipIncome = !sortedRoots.contains { $0 == document.root(for: .income) || $0.hasPrefix(incomePrefix) }

        var relevantAccountID: [String: Int] = [:]
        relevantAccountID.reserveCapacity(document.accounts.count)
        var relevantNames: [String] = []
        var balances: [[String: FastDecimalSum]] = []
        var costed: [Set<String>] = []

        @inline(__always)
        func resolveRelevantID(_ account: String) -> Int {
            if skipExpenses && account.hasPrefix(expensesPrefix) { return -1 }
            if skipIncome && account.hasPrefix(incomePrefix) { return -1 }
            if let cached = relevantAccountID[account] { return cached }
            if sortedRoots.contains(where: { LedgerDocument.contains(account, in: $0) }) {
                let id = relevantNames.count
                relevantNames.append(account)
                balances.append([:])
                costed.append([])
                relevantAccountID[account] = id
                return id
            }
            relevantAccountID[account] = -1
            return -1
        }

        var pads: [String: Pad] = [:]
        var index = 0
        var generated: [LedgerTransaction] = []
        let ordered = checks.enumerated().sorted { lhs, rhs in
            if lhs.element.date != rhs.element.date { return lhs.element.date < rhs.element.date }
            func isPad(_ check: LedgerCheck) -> Bool { if case .pad = check.kind { return true }; return false }
            if isPad(lhs.element) != isPad(rhs.element) { return isPad(lhs.element) }
            return lhs.offset < rhs.offset
        }.map(\.element)

        let txCount = document.transactions.count
        document.transactions.withUnsafeBufferPointer { txBuf in
            for check in ordered {
                while index < txCount && txBuf[index].date < check.date {
                    txBuf[index].postings.withUnsafeBufferPointer { posts in
                        for p in 0 ..< posts.count {
                            let id = resolveRelevantID(posts[p].account)
                            guard id >= 0, let units = posts[p].units else { continue }
                            balances[id][units.currency, default: FastDecimalSum()].add(units.number)
                            if posts[p].cost != nil { costed[id].insert(units.currency) }
                        }
                    }
                    index += 1
                }
                switch check.kind {
                case .pad(let source):
                    pads[check.account] = .init(check: check, source: source)
                case .balance(let desired, let explicit, let places):
                    let tolerance = explicit ?? (places > 0 ? unitQuantum(places: places) * document.booking.toleranceMultiplier * 2 : 0)
                    var actualSum = FastDecimalSum()
                    for id in relevantNames.indices where LedgerDocument.contains(relevantNames[id], in: check.account) {
                        if let sum = balances[id][desired.currency] {
                            actualSum.add(sum.decimalValue)
                        }
                    }
                    let actual = actualSum.decimalValue
                    let difference = desired.number - actual
                    var passed = true
                    var recordedActual: Decimal? = nil
                    if abs(difference) > tolerance {
                        var containsLots = false
                        for id in relevantNames.indices where LedgerDocument.contains(relevantNames[id], in: check.account) {
                            if costed[id].contains(desired.currency) { containsLots = true; break }
                        }
                        if var pad = pads[check.account], !containsLots, pad.used.insert(desired.currency).inserted,
                           !LedgerDocument.contains(pad.source, in: check.account) {
                            pads[check.account] = pad
                            let a = LedgerAmount(number: difference, currency: desired.currency)
                            let b = LedgerAmount(number: -difference, currency: desired.currency)
                            let checkID = resolveRelevantID(check.account)
                            if checkID >= 0 { balances[checkID][desired.currency, default: FastDecimalSum()].add(difference) }
                            let sourceID = resolveRelevantID(pad.source)
                            if sourceID >= 0 { balances[sourceID][desired.currency, default: FastDecimalSum()].addNegated(difference) }
                            generated.append(.init(id: "pad:\(pad.check.path):\(pad.check.line):\(desired.currency)", date: pad.check.date,
                                flag: "P", payee: "", narration: "Balance adjustment", tags: [], postings: [
                                    .init(account: check.account, units: a, positions: [.init(units: a, cost: nil)]),
                                    .init(account: pad.source, units: b, positions: [.init(units: b, cost: nil)])
                                ], source: nil))
                        } else {
                            passed = false
                            recordedActual = actual
                            document.notices.append(.init(path: check.path, line: check.line, message:
                                "\(check.account) has \(actual) \(desired.currency); expected \(desired.source)."))
                        }
                    }
                    document.balanceAssertions.append(.init(
                        date: check.date,
                        account: check.account,
                        amount: desired,
                        tolerance: explicit,
                        passed: passed,
                        actual: recordedActual,
                        path: check.path,
                        line: check.line
                    ))
                }
            }
        }
        if !generated.isEmpty {
            document.transactions.append(contentsOf: generated)
            document.transactions.sort { $0.date < $1.date }
        }
    }
}
