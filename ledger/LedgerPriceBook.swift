import Foundation

struct LedgerPriceBook {
    private struct Pair: Hashable {
        let from: String
        let to: String
    }

    private struct Key: Hashable {
        let pair: Pair
        let date: Date
        let use: Use
    }

    enum Use: Hashable {
        case market, acb
    }

    private enum Rate { case missing, quoted(Decimal) }
    private var series: [Pair: [LedgerPrice]] = [:]
    private var neighbors: [String: Set<String>] = [:]
    private var quoteCurrencies: [String: Set<String>] = [:]
    private var memo: [Key: Rate] = [:]
    let operating: [String]

    init(prices: [LedgerPrice], operating: [String]) {
        self.operating = operating
        for price in prices where price.currency != price.quote.currency {
            series[Pair(from: price.currency, to: price.quote.currency), default: []].append(price)
            neighbors[price.currency, default: []].insert(price.quote.currency)
            neighbors[price.quote.currency, default: []].insert(price.currency)
            quoteCurrencies[price.currency, default: []].insert(price.quote.currency)
        }
        for pair in Array(series.keys) {
            series[pair]?.sort {
                if $0.date != $1.date { return $0.date < $1.date }
                if $0.implicit != $1.implicit { return $0.implicit }
                return false
            }
        }
    }

    func isMoney(_ code: String) -> Bool { operating.contains(code) || LedgerFormat.isMoney(code) }

    func marketRate(_ commodity: String, preferred: String?, on date: Date) -> LedgerAmount? {
        let preferences = (preferred.map { [$0] } ?? []) + operating + (quoteCurrencies[commodity] ?? []).sorted()
        for code in preferences where code != commodity {
            if let quote = direct(commodity, code, on: date) { return .init(number: quote, currency: code) }
        }
        return nil
    }

    mutating func rate(_ from: String, _ to: String, on date: Date, use: Use = .market) -> Decimal? {
        if from == to { return 1 }
        let key = Key(pair: Pair(from: from, to: to), date: date, use: use)
        if let cached = memo[key] {
            switch cached { case .missing: return nil; case .quoted(let number): return number }
        }
        let result = direct(from, to, on: date, use: use) ?? viaCurrency(from, to, on: date, use: use)
        memo[key] = result.map(Rate.quoted) ?? .missing
        return result
    }

    private func viaCurrency(_ from: String, _ to: String, on date: Date, use: Use) -> Decimal? {
        var seen: Set<String> = [from]
        var queue: [(String, Decimal)] = [(from, 1)]
        var index = 0
        while index < queue.count {
            let (node, scale) = queue[index]
            index += 1
            let next = (neighbors[node] ?? []).filter { $0 == to || isMoney($0) }.sorted()
            for code in next where !seen.contains(code) {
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
        guard let prices = series[Pair(from: from, to: to)] else { return nil }
        var low = 0
        var high = prices.count
        while low < high {
            let mid = (low + high) / 2
            if prices[mid].date <= date { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return nil }
        let latest = prices[low - 1]
        if use == .market { return latest.quote.number }
        // The ACB calculator sorts its same-day FX observations by quote value.
        var number = latest.quote.number
        for i in (0..<(low - 1)).reversed() {
            guard prices[i].date == latest.date else { break }
            number = max(number, prices[i].quote.number)
        }
        return number
    }
}
