import Foundation
import OSLog

/// Replicates `bean-price --update -w 3` (Yahoo Finance) and `fetch_exchange_rates.py`
/// (Bank of Canada USD/CAD) natively in the background on app open.
enum LedgerPriceUpdater {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let logger = Logger(subsystem: "com.cameronbothner.lupine", category: "PriceUpdater")
    static let maxWorkers = 3
    private static let maxLookbackDays = 365
    private static let bocLegacyStart = LedgerDates.parse("2007-05-01")!
    private static let bocModernStart = LedgerDates.parse("2017-01-03")!
    private static let yahooHosts = ["query1.finance.yahoo.com", "query2.finance.yahoo.com"]
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = maxWorkers
        return URLSession(configuration: config)
    }()

    struct Job: Hashable, Sendable {
        var commodity: String
        var source: LedgerPriceSource
        var startDate: Date
        var endDate: Date
        var existingDates: Set<Date>
    }

    struct Plan: Equatable, Sendable {
        var targetFile: String
        var yahooJobs: [Job]
        var fetchBankOfCanadaUSDCAD: Bool
    }

    struct PricePoint: Equatable, Sendable {
        var date: Date
        var commodity: String
        var quoteCurrency: String
        var numberText: String
    }

    struct UpdateResult: Equatable, Sendable {
        var targetFile: String
        var lines: [String]
        var attemptedNetwork: Bool
        var hadNetworkSuccess: Bool
        var hadTransientFailure: Bool
    }

    // MARK: - Daily gate

    static func dailyKey(for storageKey: String) -> String {
        "lupine.price-update.v2:" + storageKey
    }

    static func dailyKey(for folder: URL) -> String {
        dailyKey(for: folder.standardizedFileURL.path)
    }

    static func shouldRun(for storageKey: String, today: Date, defaults: UserDefaults = .standard) -> Bool {
        defaults.string(forKey: dailyKey(for: storageKey)) != LedgerDates.iso(today)
    }

    static func shouldRun(for folder: URL, today: Date, defaults: UserDefaults = .standard) -> Bool {
        shouldRun(for: folder.standardizedFileURL.path, today: today, defaults: defaults)
    }

    static func markRan(for storageKey: String, today: Date, defaults: UserDefaults = .standard) {
        defaults.set(LedgerDates.iso(today), forKey: dailyKey(for: storageKey))
    }

    static func markRan(for folder: URL, today: Date, defaults: UserDefaults = .standard) {
        markRan(for: folder.standardizedFileURL.path, today: today, defaults: defaults)
    }

    // MARK: - Planning

    static func targetFile(in document: LedgerDocument) -> String {
        if document.files.contains("prices.beancount") { return "prices.beancount" }
        if let match = document.files.first(where: {
            let name = URL(fileURLWithPath: $0).lastPathComponent.lowercased()
            return name == "prices.beancount" || name == "prices.bean"
        }) {
            return match
        }
        if let lastPriceFile = document.priceFiles.last, document.files.contains(lastPriceFile) {
            return lastPriceFile
        }
        return document.root
    }

    static func plan(for document: LedgerDocument, today: Date) -> Plan {
        let day = LedgerDates.calendar.startOfDay(for: today)
        let target = targetFile(in: document)

        struct HoldingKey: Hashable {
            var commodity: String
            var costCurrency: String?
        }
        var balances: [HoldingKey: Decimal] = [:]
        var categories: [String: LedgerCategory?] = [:]
        categories.reserveCapacity(document.accounts.count)
        for tx in document.transactions where tx.date <= day {
            for post in tx.postings {
                let category: LedgerCategory?
                if let cached = categories[post.account] {
                    category = cached
                } else {
                    let resolved = document.category(of: post.account)
                    categories[post.account] = resolved
                    category = resolved
                }
                guard category == .assets || category == .liabilities else { continue }
                post.forEachPosition { position in
                    let key = HoldingKey(commodity: position.units.currency, costCurrency: position.cost?.rate.currency)
                    balances[key, default: 0] += position.units.number
                }
            }
        }
        let activeHoldings = balances.filter { $0.value != 0 }.map(\.key)

        let operating = Set(document.operatingCurrencies)
        let usesUSDCAD = operating.contains("CAD") && (
            document.commodityPrices["USD"] != nil
            || document.prices.contains { $0.currency == "USD" && $0.quote.currency == "CAD" }
            || activeHoldings.contains { $0.commodity == "USD" || $0.costCurrency == "USD" }
        )

        struct Pair: Hashable {
            var base: String
            var quote: String
        }
        var existingByPair: [Pair: Set<Date>] = [:]
        for price in document.prices {
            existingByPair[Pair(base: price.currency, quote: price.quote.currency), default: []].insert(price.date)
        }

        var scheduledPairs: Set<Pair> = []
        var yahooJobs: [Job] = []
        let earliestAllowed = LedgerDates.adding(-maxLookbackDays, to: day)

        for holding in activeHoldings {
            if holding.costCurrency == nil && operating.contains(holding.commodity) { continue }
            guard let sources = document.commodityPrices[holding.commodity] else { continue }
            let yahooSources = sources.filter { $0.provider == "yahoo" }
            guard let chosen = yahooSources.first(where: { $0.quoteCurrency == holding.costCurrency }) ?? yahooSources.first else {
                continue
            }
            // Keep USD/CAD authoritative from Bank of Canada when CAD is the operating currency.
            if usesUSDCAD && holding.commodity == "USD" && chosen.quoteCurrency == "CAD" { continue }

            let pair = Pair(base: holding.commodity, quote: chosen.quoteCurrency)
            guard scheduledPairs.insert(pair).inserted else { continue }

            let existing = existingByPair[pair] ?? []
            if let latest = existing.max() {
                guard latest < day else { continue }
                let start = max(LedgerDates.adding(1, to: latest), earliestAllowed)
                yahooJobs.append(Job(commodity: holding.commodity, source: chosen, startDate: start, endDate: day, existingDates: existing))
            } else {
                let start = LedgerDates.adding(-7, to: day)
                yahooJobs.append(Job(commodity: holding.commodity, source: chosen, startDate: start, endDate: day, existingDates: existing))
            }
        }

        yahooJobs.sort { ($0.commodity, $0.source.quoteCurrency) < ($1.commodity, $1.source.quoteCurrency) }
        return Plan(targetFile: target, yahooJobs: yahooJobs, fetchBankOfCanadaUSDCAD: usesUSDCAD)
    }

    // MARK: - Execution

    static func fetchUpdates(document: LedgerDocument, today: Date, fetch: @escaping Fetch = defaultFetch) async -> UpdateResult {
        let day = LedgerDates.calendar.startOfDay(for: today)
        let updatePlan = plan(for: document, today: day)
        logger.notice("Starting price update for \(LedgerDates.iso(day), privacy: .public): \(updatePlan.yahooJobs.count) Yahoo jobs, BoC=\(updatePlan.fetchBankOfCanadaUSDCAD), target=\(updatePlan.targetFile, privacy: .public)")

        var attemptedNetwork = false
        var hadNetworkSuccess = false
        var hadTransientFailure = false
        var yahooPoints: [PricePoint] = []

        if !updatePlan.yahooJobs.isEmpty {
            attemptedNetwork = true
            let yahoo = await fetchYahooJobs(updatePlan.yahooJobs, fetch: fetch)
            yahooPoints = yahoo.points
            hadNetworkSuccess = hadNetworkSuccess || yahoo.succeeded > 0
            hadTransientFailure = hadTransientFailure || yahoo.transientFailures > 0
            logger.notice("Yahoo finished: \(yahoo.points.count) prices from \(yahoo.succeeded)/\(updatePlan.yahooJobs.count) jobs (\(yahoo.transientFailures) transient failures)")
        }

        yahooPoints.sort { ($0.date, $0.commodity, $0.quoteCurrency) < ($1.date, $1.commodity, $1.quoteCurrency) }
        var lines = yahooPoints.map { formatPriceLine($0) }

        if updatePlan.fetchBankOfCanadaUSDCAD {
            var ledgerDates = document.datedEntries
            for point in yahooPoints { ledgerDates.insert(point.date) }
            var existingUSDCAD = Set(document.prices.filter { $0.currency == "USD" && $0.quote.currency == "CAD" }.map(\.date))
            for point in yahooPoints where point.commodity == "USD" && point.quoteCurrency == "CAD" {
                existingUSDCAD.insert(point.date)
            }
            let missingDates = ledgerDates
                .subtracting(existingUSDCAD)
                .filter { $0 >= bocLegacyStart && $0 <= day }
                .sorted()
            if !missingDates.isEmpty {
                attemptedNetwork = true
                logger.notice("Fetching Bank of Canada USD/CAD for \(missingDates.count) missing dates (\(LedgerDates.iso(missingDates.first!), privacy: .public)...\(LedgerDates.iso(missingDates.last!), privacy: .public))")
                if let fxLines = await fetchBankOfCanadaRates(for: missingDates, fetch: fetch) {
                    hadNetworkSuccess = true
                    lines += fxLines
                    logger.notice("Bank of Canada finished: \(fxLines.count) rates")
                } else {
                    hadTransientFailure = true
                    logger.error("Bank of Canada fetch failed")
                }
            }
        }

        return UpdateResult(
            targetFile: updatePlan.targetFile,
            lines: lines,
            attemptedNetwork: attemptedNetwork,
            hadNetworkSuccess: hadNetworkSuccess,
            hadTransientFailure: hadTransientFailure
        )
    }

    // MARK: - Formatting

    /// Aligns Beancount price directives to match `bean-price` formatting (decimal point at column 55).
    static func formatPriceLine(_ point: PricePoint) -> String {
        let prefix = "\(LedgerDates.iso(point.date)) price \(point.commodity)"
        let intLength = point.numberText.firstIndex(of: ".").map { point.numberText.distance(from: point.numberText.startIndex, to: $0) }
            ?? point.numberText.count
        let spaces = max(2, 55 - prefix.count - intLength)
        return prefix + String(repeating: " ", count: spaces) + "\(point.numberText) \(point.quoteCurrency)"
    }

    static func formatExchangeRateLine(date: Date, rate: String, rateDate: Date) -> String {
        let note = rateDate != date ? "  ; rate from \(LedgerDates.iso(rateDate))" : ""
        return "\(LedgerDates.iso(date)) price USD  \(rate) CAD\(note)"
    }

    // MARK: - Yahoo Finance

    private enum YahooOutcome: Sendable {
        case success([PricePoint])
        case permanentFailure
        case transientFailure
    }

    private struct YahooBatchResult: Sendable {
        var points: [PricePoint]
        var succeeded: Int
        var transientFailures: Int
    }

    private static func fetchYahooJobs(_ jobs: [Job], fetch: @escaping Fetch) async -> YahooBatchResult {
        var collected: [PricePoint] = []
        var succeeded = 0
        var transientFailures = 0

        await withTaskGroup(of: YahooOutcome.self) { group in
            var nextIndex = 0
            let initial = min(maxWorkers, jobs.count)
            for _ in 0..<initial {
                let job = jobs[nextIndex]
                nextIndex += 1
                group.addTask { await fetchYahoo(job: job, fetch: fetch) }
            }

            while let outcome = await group.next() {
                switch outcome {
                case .success(let points):
                    succeeded += 1
                    collected += points
                case .transientFailure:
                    transientFailures += 1
                case .permanentFailure:
                    break
                }
                if nextIndex < jobs.count && !Task.isCancelled {
                    let job = jobs[nextIndex]
                    nextIndex += 1
                    group.addTask { await fetchYahoo(job: job, fetch: fetch) }
                }
            }
        }

        return YahooBatchResult(points: collected, succeeded: succeeded, transientFailures: transientFailures)
    }

    private static func fetchYahoo(job: Job, fetch: @escaping Fetch) async -> YahooOutcome {
        let retryDelaysMs = [600, 1500]
        var lastError = "unknown"

        for attempt in 0...retryDelaysMs.count {
            if Task.isCancelled { return .transientFailure }
            let host = yahooHosts[attempt % yahooHosts.count]
            guard let url = yahooChartURL(ticker: job.source.ticker, start: job.startDate, end: job.endDate, host: host) else {
                return .permanentFailure
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            do {
                let (data, response) = try await fetch(request)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 404 {
                        logger.warning("Yahoo 404 for \(job.commodity, privacy: .public) (\(job.source.ticker, privacy: .public))")
                        return .permanentFailure
                    }
                    if !(200...299).contains(http.statusCode) {
                        lastError = "HTTP \(http.statusCode) on \(host)"
                        if attempt < retryDelaysMs.count {
                            try? await Task.sleep(for: .milliseconds(retryDelaysMs[attempt]))
                            continue
                        }
                        logger.warning("Yahoo failed for \(job.commodity, privacy: .public) (\(job.source.ticker, privacy: .public)): \(lastError, privacy: .public)")
                        return .transientFailure
                    }
                }
                if let points = parseYahooChart(data, job: job) {
                    return .success(points)
                }
                lastError = "unparseable chart JSON on \(host)"
                if attempt < retryDelaysMs.count {
                    try? await Task.sleep(for: .milliseconds(retryDelaysMs[attempt]))
                    continue
                }
                logger.warning("Yahoo parse failed for \(job.commodity, privacy: .public) (\(job.source.ticker, privacy: .public)): \(lastError, privacy: .public)")
                return .transientFailure
            } catch {
                lastError = "\(error.localizedDescription) on \(host)"
                if attempt < retryDelaysMs.count {
                    try? await Task.sleep(for: .milliseconds(retryDelaysMs[attempt]))
                    continue
                }
                logger.warning("Yahoo failed for \(job.commodity, privacy: .public) (\(job.source.ticker, privacy: .public)): \(lastError, privacy: .public)")
                return .transientFailure
            }
        }
        return .transientFailure
    }

    static func yahooChartURL(ticker: String, start: Date, end: Date, host: String = "query1.finance.yahoo.com") -> URL? {
        guard let encoded = ticker.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        let period1 = Int(LedgerDates.adding(-2, to: start).timeIntervalSince1970)
        let period2 = Int(LedgerDates.adding(2, to: end).timeIntervalSince1970)
        return URL(string: "https://\(host)/v8/finance/chart/\(encoded)?period1=\(period1)&period2=\(period2)&interval=1d&includePrePost=false")
    }

    static func parseYahooChart(_ data: Data, job: Job) -> [PricePoint]? {
        struct Envelope: Decodable {
            struct Chart: Decodable {
                struct Result: Decodable {
                    struct Meta: Decodable {
                        var exchangeTimezoneName: String?
                        var gmtoffset: Int?
                        var priceHint: Int?
                        var regularMarketPrice: Double?
                        var regularMarketTime: Int?
                    }
                    struct Indicators: Decodable {
                        struct Quote: Decodable {
                            var close: [Double?]?
                        }
                        var quote: [Quote]?
                    }
                    var meta: Meta?
                    var timestamp: [Int]?
                    var indicators: Indicators?
                }
                var result: [Result]?
            }
            var chart: Chart?
        }

        guard let decoded = try? JSONDecoder().decode(Envelope.self, from: data),
              let result = decoded.chart?.result?.first else { return nil }

        let tz = result.meta?.exchangeTimezoneName.flatMap(TimeZone.init(identifier:))
            ?? result.meta?.gmtoffset.flatMap(TimeZone.init(secondsFromGMT:))
            ?? TimeZone(secondsFromGMT: 0)!
        var exchangeCalendar = Calendar(identifier: .gregorian)
        exchangeCalendar.timeZone = tz

        let rawHint = result.meta?.priceHint ?? 2
        let places = min(max(rawHint, 2), 4)

        func tradingDay(from unixSeconds: Int) -> Date? {
            let instant = Date(timeIntervalSince1970: Double(unixSeconds))
            let comps = exchangeCalendar.dateComponents([.year, .month, .day], from: instant)
            return LedgerDates.calendar.date(from: DateComponents(year: comps.year, month: comps.month, day: comps.day))
        }

        var byDate: [Date: Double] = [:]
        if let timestamps = result.timestamp, let closes = result.indicators?.quote?.first?.close {
            let count = min(timestamps.count, closes.count)
            for i in 0..<count {
                guard let raw = closes[i], raw.isFinite, raw > 0,
                      let day = tradingDay(from: timestamps[i]) else { continue }
                let value = job.source.invert ? (1.0 / raw) : raw
                guard value.isFinite, value > 0 else { continue }
                byDate[day] = value
            }
        }
        if byDate.isEmpty,
           let marketTime = result.meta?.regularMarketTime,
           let marketPrice = result.meta?.regularMarketPrice,
           marketPrice.isFinite, marketPrice > 0,
           let day = tradingDay(from: marketTime) {
            let value = job.source.invert ? (1.0 / marketPrice) : marketPrice
            if value.isFinite && value > 0 { byDate[day] = value }
        }

        return byDate.keys.sorted().compactMap { date -> PricePoint? in
            guard date >= job.startDate, date <= job.endDate, !job.existingDates.contains(date),
                  let price = byDate[date] else { return nil }
            let formatted = String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), price)
            return PricePoint(date: date, commodity: job.commodity, quoteCurrency: job.source.quoteCurrency, numberText: formatted)
        }
    }

    // MARK: - Bank of Canada Valet API

    private static func fetchBankOfCanadaRates(for missingDates: [Date], fetch: @escaping Fetch) async -> [String]? {
        guard let first = missingDates.first, let last = missingDates.last else { return [] }
        let start = LedgerDates.adding(-14, to: first)
        let seriesList = start < bocModernStart ? ["FXUSDCAD", "IEXE0101"] : ["FXUSDCAD"]

        var rates: [Date: String] = [:]
        var anySucceeded = false
        for series in seriesList {
            guard let url = bankOfCanadaURL(series: series, start: start, end: last) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            for attempt in 0...1 {
                do {
                    let (data, response) = try await fetch(request)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        logger.warning("BoC \(series, privacy: .public) HTTP \(http.statusCode) (attempt \(attempt + 1))")
                        if attempt == 0 {
                            try? await Task.sleep(for: .milliseconds(800))
                            continue
                        }
                        break
                    }
                    if let parsed = parseBankOfCanada(data, series: series) {
                        anySucceeded = true
                        for (date, value) in parsed where rates[date] == nil {
                            rates[date] = value
                        }
                        break
                    }
                } catch {
                    logger.warning("BoC \(series, privacy: .public) error (attempt \(attempt + 1)): \(error.localizedDescription, privacy: .public)")
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(800))
                        continue
                    }
                }
            }
        }
        guard anySucceeded else { return nil }
        return buildExchangeRateLines(for: missingDates, observed: rates)
    }

    static func bankOfCanadaURL(series: String, start: Date, end: Date) -> URL? {
        URL(string: "https://www.bankofcanada.ca/valet/observations/\(series)/json?start_date=\(LedgerDates.iso(start))&end_date=\(LedgerDates.iso(end))")
    }

    static func parseBankOfCanada(_ data: Data, series: String) -> [Date: String]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let observations = root["observations"] as? [[String: Any]] else { return nil }
        var result: [Date: String] = [:]
        for item in observations {
            guard let dateString = item["d"] as? String,
                  let date = LedgerDates.parse(dateString),
                  let seriesDict = item[series] as? [String: Any],
                  let valueString = seriesDict["v"] as? String,
                  let decimal = Beancount.decimal(valueString), decimal > 0 else { continue }
            result[date] = valueString
        }
        return result
    }

    static func buildExchangeRateLines(for missingDates: [Date], observed: [Date: String]) -> [String] {
        let sortedDates = observed.keys.sorted()
        guard !sortedDates.isEmpty else { return [] }
        var lines: [String] = []
        for target in missingDates {
            guard let rateDate = latestOnOrBefore(target, in: sortedDates),
                  let rate = observed[rateDate] else { continue }
            lines.append(formatExchangeRateLine(date: target, rate: rate, rateDate: rateDate))
        }
        return lines
    }

    private static func latestOnOrBefore(_ target: Date, in sortedDates: [Date]) -> Date? {
        var lo = 0
        var hi = sortedDates.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sortedDates[mid] <= target { lo = mid + 1 }
            else { hi = mid }
        }
        return lo > 0 ? sortedDates[lo - 1] : nil
    }

    // MARK: - Default networking

    private static let defaultFetch: Fetch = { request in
        try await session.data(for: request)
    }
}
