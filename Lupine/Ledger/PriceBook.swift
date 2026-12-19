import Foundation

/// Immutable, pre-sorted price lookup index cached on `LedgerDocument` so reports,
/// budgets, and ACB analyses avoid re-indexing tens of thousands of prices on every build.
struct LedgerPriceIndex: Sendable {
    struct Pair: Hashable, Sendable {
        let from: String
        let to: String
    }

    struct Entry: Sendable {
        let date: Date
        let number: Decimal
        let implicit: Bool
    }

    let series: [Pair: [Entry]]
    let neighbors: [String: [String]]
    let quoteCurrencies: [String: [String]]
    let sourceCount: Int

    static let empty = LedgerPriceIndex(prices: [])

    private struct SendableMutPtr<T>: @unchecked Sendable {
        let base: UnsafeMutablePointer<T>
    }

    init(prices: [LedgerPrice]) {
        sourceCount = prices.count
        guard !prices.isEmpty else {
            series = [:]
            neighbors = [:]
            quoteCurrencies = [:]
            return
        }

        let total = prices.count
        var pairKeys: [Pair] = []
        var buckets: [[Entry]] = []

        if total >= 8_192 {
            let chunkCount = min(8, max(2, total / 4_096))
            let chunkPtr = UnsafeMutablePointer<[Pair: [Entry]]?>.allocate(capacity: chunkCount)
            chunkPtr.initialize(repeating: nil, count: chunkCount)
            defer {
                chunkPtr.deinitialize(count: chunkCount)
                chunkPtr.deallocate()
            }
            let chunkBox = SendableMutPtr(base: chunkPtr)
            DispatchQueue.concurrentPerform(iterations: chunkCount) { c in
                let lo = (total * c) / chunkCount
                let hi = (total * (c + 1)) / chunkCount
                var local: [Pair: [Entry]] = [:]
                local.reserveCapacity(64)
                prices.withUnsafeBufferPointer { buf in
                    for i in lo ..< hi {
                        let from = buf[i].currency
                        let to = buf[i].quote.currency
                        if from == to { continue }
                        local[Pair(from: from, to: to), default: []].append(
                            Entry(date: buf[i].date, number: buf[i].quote.number, implicit: buf[i].implicit)
                        )
                    }
                }
                chunkBox.base[c] = local
            }
            var counts: [Pair: Int] = [:]
            var pairIdx: [Pair: Int] = [:]
            for c in 0 ..< chunkCount {
                guard let local = chunkPtr[c] else { continue }
                for (pair, arr) in local {
                    counts[pair, default: 0] += arr.count
                    if pairIdx[pair] == nil {
                        pairIdx[pair] = pairKeys.count
                        pairKeys.append(pair)
                    }
                }
            }
            buckets = pairKeys.map { pair in
                var arr: [Entry] = []
                arr.reserveCapacity(counts[pair] ?? 0)
                return arr
            }
            for c in 0 ..< chunkCount {
                guard let local = chunkPtr[c] else { continue }
                for (pair, arr) in local {
                    buckets[pairIdx[pair]!].append(contentsOf: arr)
                }
            }
        } else {
            var pairIndex: [Pair: Int] = [:]
            var lastFrom = ""
            var lastTo = ""
            var lastBucket = -1
            prices.withUnsafeBufferPointer { buf in
                for i in 0 ..< total {
                    let from = buf[i].currency
                    let to = buf[i].quote.currency
                    if from == to { continue }
                    let bucketIdx: Int
                    if lastBucket >= 0 && from == lastFrom && to == lastTo {
                        bucketIdx = lastBucket
                    } else {
                        let pair = Pair(from: from, to: to)
                        if let existing = pairIndex[pair] {
                            bucketIdx = existing
                        } else {
                            bucketIdx = buckets.count
                            pairIndex[pair] = bucketIdx
                            pairKeys.append(pair)
                            buckets.append([])
                        }
                        lastFrom = from
                        lastTo = to
                        lastBucket = bucketIdx
                    }
                    buckets[bucketIdx].append(Entry(date: buf[i].date, number: buf[i].quote.number, implicit: buf[i].implicit))
                }
            }
        }

        let pairCount = pairKeys.count
        let sortedPtr = UnsafeMutablePointer<[Entry]?>.allocate(capacity: pairCount)
        sortedPtr.initialize(repeating: nil, count: pairCount)
        defer {
            sortedPtr.deinitialize(count: pairCount)
            sortedPtr.deallocate()
        }
        let sortedBox = SendableMutPtr(base: sortedPtr)
        let finalBuckets = buckets

        @Sendable func sortBucket(_ i: Int) {
            var entries = finalBuckets[i]
            if entries.count > 1 {
                var sorted = true
                for j in 1 ..< entries.count {
                    let prev = entries[j - 1]
                    let cur = entries[j]
                    if cur.date < prev.date || (cur.date == prev.date && cur.implicit && !prev.implicit) {
                        sorted = false
                        break
                    }
                }
                if !sorted {
                    entries.sort {
                        if $0.date != $1.date { return $0.date < $1.date }
                        if $0.implicit != $1.implicit { return $0.implicit }
                        return false
                    }
                }
            }
            sortedBox.base[i] = entries
        }

        if pairCount > 1 && total >= 4_096 {
            DispatchQueue.concurrentPerform(iterations: pairCount, execute: sortBucket)
        } else {
            for i in 0 ..< pairCount { sortBucket(i) }
        }

        var builtSeries: [Pair: [Entry]] = [:]
        builtSeries.reserveCapacity(pairCount)
        var neighborSets: [String: Set<String>] = [:]
        var quoteSets: [String: Set<String>] = [:]

        for i in 0 ..< pairCount {
            let pair = pairKeys[i]
            builtSeries[pair] = sortedPtr[i] ?? []
            neighborSets[pair.from, default: []].insert(pair.to)
            neighborSets[pair.to, default: []].insert(pair.from)
            quoteSets[pair.from, default: []].insert(pair.to)
        }

        var builtNeighbors: [String: [String]] = [:]
        builtNeighbors.reserveCapacity(neighborSets.count)
        for (k, v) in neighborSets { builtNeighbors[k] = v.sorted() }

        var builtQuotes: [String: [String]] = [:]
        builtQuotes.reserveCapacity(quoteSets.count)
        for (k, v) in quoteSets { builtQuotes[k] = v.sorted() }

        series = builtSeries
        neighbors = builtNeighbors
        quoteCurrencies = builtQuotes
    }
}

struct LedgerPriceBook {
    private typealias Pair = LedgerPriceIndex.Pair

    private struct Key: Hashable {
        let pair: Pair
        let date: Date
        let use: Use
    }

    private struct MarketKey: Hashable {
        let commodity: String
        let preferred: String?
        let date: Date
    }

    enum Use: Hashable {
        case market, acb
    }

    private enum Rate { case missing, quoted(Decimal) }
    private enum MarketQuote { case missing, quoted(LedgerAmount) }

    private let index: LedgerPriceIndex
    private var memo: [Key: Rate] = [:]
    private var marketMemo: [MarketKey: MarketQuote] = [:]
    let operating: [String]
    private let operatingSet: Set<String>

    init(prices: [LedgerPrice], operating: [String]) {
        self.index = prices.isEmpty ? .empty : LedgerPriceIndex(prices: prices)
        self.operating = operating
        self.operatingSet = Set(operating)
    }

    init(document: LedgerDocument, operating: [String]? = nil) {
        if let cached = document.priceIndex, cached.sourceCount == document.prices.count {
            self.index = cached
        } else {
            self.index = document.prices.isEmpty ? .empty : LedgerPriceIndex(prices: document.prices)
        }
        let ops = operating ?? document.operatingCurrencies
        self.operating = ops
        self.operatingSet = Set(ops)
    }

    @inline(__always)
    func isMoney(_ code: String) -> Bool { operatingSet.contains(code) || LedgerFormat.isMoney(code) }

    mutating func marketRate(_ commodity: String, preferred: String?, on date: Date) -> LedgerAmount? {
        guard !index.series.isEmpty else { return nil }
        let key = MarketKey(commodity: commodity, preferred: preferred, date: date)
        if let cached = marketMemo[key] {
            switch cached {
            case .missing: return nil
            case .quoted(let amount): return amount
            }
        }
        var found: LedgerAmount? = nil
        if let preferred, preferred != commodity, let quote = direct(commodity, preferred, on: date) {
            found = .init(number: quote, currency: preferred)
        }
        if found == nil {
            for code in operating where code != commodity && code != preferred {
                if let quote = direct(commodity, code, on: date) {
                    found = .init(number: quote, currency: code)
                    break
                }
            }
        }
        if found == nil, let quotes = index.quoteCurrencies[commodity] {
            for code in quotes where code != commodity && code != preferred && !operatingSet.contains(code) {
                if let quote = direct(commodity, code, on: date) {
                    found = .init(number: quote, currency: code)
                    break
                }
            }
        }
        marketMemo[key] = found.map(MarketQuote.quoted) ?? .missing
        return found
    }

    mutating func rate(_ from: String, _ to: String, on date: Date, use: Use = .market) -> Decimal? {
        if from == to { return 1 }
        guard !index.series.isEmpty else { return nil }
        let key = Key(pair: Pair(from: from, to: to), date: date, use: use)
        if let cached = memo[key] {
            switch cached { case .missing: return nil; case .quoted(let number): return number }
        }
        let result = direct(from, to, on: date, use: use) ?? viaCurrency(from, to, on: date, use: use)
        memo[key] = result.map(Rate.quoted) ?? .missing
        return result
    }

    private func viaCurrency(_ from: String, _ to: String, on date: Date, use: Use) -> Decimal? {
        guard index.neighbors[from] != nil else { return nil }
        var seen: Set<String> = [from]
        var queue: [(String, Decimal)] = [(from, 1)]
        var qIdx = 0
        while qIdx < queue.count {
            let (node, scale) = queue[qIdx]
            qIdx += 1
            guard let next = index.neighbors[node] else { continue }
            for code in next where (code == to || isMoney(code)) && !seen.contains(code) {
                guard let edge = direct(node, code, on: date, use: use) else { continue }
                let factor = scale * edge
                if code == to { return factor }
                seen.insert(code)
                queue.append((code, factor))
            }
        }
        return nil
    }

    private func direct(_ from: String, _ to: String, on date: Date, use: Use = .market) -> Decimal? {
        if let forward = latest(from, to, on: date, use: use) { return forward }
        guard let reverse = latest(to, from, on: date, use: use), reverse != 0 else { return nil }
        return 1 / reverse
    }

    private func latest(_ from: String, _ to: String, on date: Date, use: Use) -> Decimal? {
        guard let prices = index.series[Pair(from: from, to: to)] else { return nil }
        var low = 0
        var high = prices.count
        while low < high {
            let mid = (low + high) >> 1
            if prices[mid].date <= date { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let latest = prices[low - 1]
        if use == .market { return latest.number }
        // The ACB calculator sorts its same-day FX observations by quote value.
        var number = latest.number
        for i in (0..<(low - 1)).reversed() {
            guard prices[i].date == latest.date else { break }
            number = max(number, prices[i].number)
        }
        return number
    }
}
