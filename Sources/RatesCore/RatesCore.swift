import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Vapor
import AsyncHTTPClient

public enum RatesPolicy {
    public static let spotRefreshMs: Int64 = 5 * 60 * 1_000
    public static let spotMaxAgeMs: Int64 = 30 * 60 * 1_000
    public static let fxFailureGraceMs: Int64 = 24 * 60 * 60 * 1_000
    public static let failureRetryMs: Int64 = 60 * 1_000
    public static let supportedCurrencies: [String] = [
        "USD", "EUR", "GBP", "JPY", "CNY", "AUD", "CAD", "CHF", "HKD", "SGD",
        "NZD", "SEK", "NOK", "DKK", "PLN", "CZK", "HUF", "RON", "TRY", "BRL",
        "MXN", "INR", "KRW", "IDR", "THB", "PHP", "MYR", "ZAR", "ILS", "ISK",
        "AED", "ARS", "COP", "NGN", "TWD", "UAH",
    ]

    // Frankfurter publishes the latest working-day rates around 16:00 in
    // Europe/Berlin. Recheck on demand after 18:00, including the same day if
    // the initial cold-cache fetch happened before the publication window.
    // Weekends are skipped; holidays may still return the last published date.
    public static func nextFXRefreshMs(after fetchedAtMs: Int64) -> Int64 {
        var calendar = Calendar(identifier: .gregorian)
        guard let berlin = TimeZone(identifier: "Europe/Berlin") else { return fetchedAtMs }
        calendar.timeZone = berlin
        var cursor = Date(timeIntervalSince1970: TimeInterval(fetchedAtMs) / 1_000)
        for _ in 0..<8 {
            guard let candidate = calendar.nextDate(
                after: cursor, matching: DateComponents(hour: 18, minute: 0, second: 0),
                matchingPolicy: .nextTime
            ) else { return fetchedAtMs }
            let weekday = calendar.component(.weekday, from: candidate)
            if weekday != 1 && weekday != 7 {
                return Int64(candidate.timeIntervalSince1970 * 1_000)
            }
            cursor = candidate
        }
        return fetchedAtMs
    }
}

public struct RateQuote: Content, Sendable {
    public let base: String
    public let quote: String
    public let fiatPerXmr: String
    public let checkedAtMs: Int64
    public let expiresAtMs: Int64
    public let fxReferenceDate: String?

    enum CodingKeys: String, CodingKey {
        case base, quote
        case fiatPerXmr = "fiat_per_xmr"
        case checkedAtMs = "checked_at_ms"
        case expiresAtMs = "expires_at_ms"
        case fxReferenceDate = "fx_reference_date"
    }
}

public enum SpotPair: Sendable {
    case usd, eur
    var krakenCode: String { self == .usd ? "XMRUSD" : "XMREUR" }
}

public protocol RatesProvider: Sendable {
    func fetchSpot(_ pair: SpotPair) async throws -> Decimal
    func fetchFX() async throws -> FXRateTable
}

public struct FXRateTable: Sendable {
    public let rates: [String: Decimal]
    public let referenceDates: [String: String]

    public init(rates: [String: Decimal], referenceDates: [String: String]) {
        self.rates = rates
        self.referenceDates = referenceDates
    }
}

private struct SpotEntry: Codable, Sendable {
    let value: String
    let fetchedAtMs: Int64
}

private struct FxEntry: Codable, Sendable {
    let date: String
    let rates: [String: String]
    // Optional to read the v1 cache snapshots written before per-currency dates were stored.
    let referenceDates: [String: String]?
    let fetchedAtMs: Int64
}

private struct CacheState: Codable, Sendable {
    var usd: SpotEntry?
    var eur: SpotEntry?
    var fx: FxEntry?
}

public actor RatesCache {
    private let file: URL
    private let clock: @Sendable () -> Int64
    private var state: CacheState
    private var usdTask: Task<SpotEntry, Error>?
    private var eurTask: Task<SpotEntry, Error>?
    private var fxTask: Task<FxEntry, Error>?
    private var nextUsdRetryMs: Int64 = 0
    private var nextEurRetryMs: Int64 = 0
    private var nextFxRetryMs: Int64 = 0

    public init(
        file: URL,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    ) {
        self.file = file
        self.clock = clock
        if let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode(CacheState.self, from: data) {
            state = decoded
        } else {
            state = CacheState()
        }
    }

    public func quote(for currency: String, provider: any RatesProvider) async -> RateQuote? {
        let code = currency.uppercased()
        guard RatesPolicy.supportedCurrencies.contains(code) else { return nil }

        let spot: SpotEntry?
        let fx: FxEntry?
        switch code {
        case "USD":
            spot = await resolveSpot(.usd, provider: provider)
            fx = nil
        case "EUR":
            spot = await resolveSpot(.eur, provider: provider)
            fx = nil
        default:
            async let pendingSpot = resolveSpot(.usd, provider: provider)
            async let pendingFx = resolveFX(provider: provider)
            (spot, fx) = await (pendingSpot, pendingFx)
        }

        let now = clock()
        guard let spot,
              isUsable(spot.fetchedAtMs, maxAgeMs: RatesPolicy.spotMaxAgeMs, nowMs: now),
              let spotValue = positiveDecimal(spot.value)
        else { return nil }

        var value = spotValue
        var expiry = spot.fetchedAtMs + RatesPolicy.spotMaxAgeMs
        if code != "USD" && code != "EUR" {
            guard let fx,
                  isUsableFX(fx, nowMs: now),
                  let fxRaw = fx.rates[code], let fxValue = positiveDecimal(fxRaw)
            else { return nil }
            value *= fxValue
            guard !value.isNaN, value > 0 else { return nil }
            expiry = min(expiry, fxExpiryMs(fx))
        }
        guard expiry > now else { return nil }
        return RateQuote(
            base: "XMR", quote: code, fiatPerXmr: Self.decimalString(value),
            checkedAtMs: spot.fetchedAtMs, expiresAtMs: expiry,
            fxReferenceDate: fx?.referenceDates?[code] ?? fx?.date
        )
    }

    /// Return every currently usable supported quote in one snapshot for service consumers.
    public func snapshot(provider: any RatesProvider) async -> [String: RateQuote] {
        var quotes: [String: RateQuote] = [:]
        for currency in RatesPolicy.supportedCurrencies {
            if let quote = await quote(for: currency, provider: provider) {
                quotes[currency] = quote
            }
        }
        return quotes
    }

    private func resolveSpot(_ pair: SpotPair, provider: any RatesProvider) async -> SpotEntry? {
        let now = clock()
        let cached = pair == .usd ? state.usd : state.eur
        if let cached,
           isUsable(cached.fetchedAtMs, maxAgeMs: RatesPolicy.spotRefreshMs, nowMs: now),
           positiveDecimal(cached.value) != nil {
            return cached
        }
        let nextRetry = pair == .usd ? nextUsdRetryMs : nextEurRetryMs
        if now < nextRetry {
            return usableSpot(cached, nowMs: now)
        }

        let task: Task<SpotEntry, Error>
        if let existing = pair == .usd ? usdTask : eurTask {
            task = existing
        } else {
            let clock = self.clock
            task = Task {
                let value = try await provider.fetchSpot(pair)
                guard !value.isNaN, value > 0 else { throw RatesFetchError.invalidResponse }
                return SpotEntry(value: Self.decimalString(value), fetchedAtMs: clock())
            }
            if pair == .usd { usdTask = task } else { eurTask = task }
        }

        do {
            let fresh = try await task.value
            if pair == .usd { state.usd = fresh; usdTask = nil; nextUsdRetryMs = 0 }
            else { state.eur = fresh; eurTask = nil; nextEurRetryMs = 0 }
            persistBestEffort()
            return fresh
        } catch {
            let retryAt = clock() + RatesPolicy.failureRetryMs
            if pair == .usd { usdTask = nil; nextUsdRetryMs = retryAt }
            else { eurTask = nil; nextEurRetryMs = retryAt }
            let fallback = pair == .usd ? state.usd : state.eur
            return usableSpot(fallback, nowMs: clock())
        }
    }

    private func resolveFX(provider: any RatesProvider) async -> FxEntry? {
        let now = clock()
        if let cached = state.fx,
           cached.fetchedAtMs > 0, now >= cached.fetchedAtMs,
           now < RatesPolicy.nextFXRefreshMs(after: cached.fetchedAtMs) {
            return cached
        }
        if now < nextFxRetryMs {
            return usableFX(state.fx, nowMs: now)
        }

        let task: Task<FxEntry, Error>
        if let existing = fxTask {
            task = existing
        } else {
            let clock = self.clock
            task = Task {
                let fetched = try await provider.fetchFX()
                guard !fetched.rates.isEmpty else { throw RatesFetchError.invalidResponse }
                let valid = fetched.rates.filter { !$0.value.isNaN && $0.value > 0 }
                    .mapValues(Self.decimalString)
                guard !valid.isEmpty else { throw RatesFetchError.invalidResponse }
                let dates = fetched.referenceDates.filter { valid[$0.key] != nil }
                let latestDate = dates.values.max() ?? ""
                return FxEntry(
                    date: latestDate,
                    rates: valid,
                    referenceDates: dates,
                    fetchedAtMs: clock()
                )
            }
            fxTask = task
        }

        do {
            let fresh = try await task.value
            state.fx = fresh
            fxTask = nil
            nextFxRetryMs = 0
            persistBestEffort()
            return fresh
        } catch {
            fxTask = nil
            nextFxRetryMs = clock() + RatesPolicy.failureRetryMs
            return usableFX(state.fx, nowMs: clock())
        }
    }

    private func usableSpot(_ entry: SpotEntry?, nowMs: Int64) -> SpotEntry? {
        guard let entry,
              isUsable(entry.fetchedAtMs, maxAgeMs: RatesPolicy.spotMaxAgeMs, nowMs: nowMs),
              positiveDecimal(entry.value) != nil else { return nil }
        return entry
    }

    private func usableFX(_ entry: FxEntry?, nowMs: Int64) -> FxEntry? {
        guard let entry,
              isUsableFX(entry, nowMs: nowMs)
        else { return nil }
        return entry
    }

    private func isUsableFX(_ entry: FxEntry, nowMs: Int64) -> Bool {
        entry.fetchedAtMs > 0 && nowMs >= entry.fetchedAtMs && nowMs < fxExpiryMs(entry)
    }

    private func fxExpiryMs(_ entry: FxEntry) -> Int64 {
        RatesPolicy.nextFXRefreshMs(after: entry.fetchedAtMs) + RatesPolicy.fxFailureGraceMs
    }

    private func persistBestEffort() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: file, options: .atomic)
    }

    private func isUsable(_ fetchedAt: Int64, maxAgeMs: Int64, nowMs: Int64) -> Bool {
        fetchedAt > 0 && nowMs >= fetchedAt && nowMs - fetchedAt < maxAgeMs
    }

    private func positiveDecimal(_ raw: String) -> Decimal? {
        guard let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN, value > 0 else { return nil }
        return value
    }

    private static func decimalString(_ value: Decimal) -> String {
        NSDecimalNumber(decimal: value).stringValue
    }
}

public struct UpstreamRatesProvider: RatesProvider {
    static let maximumResponseBytes = 128 * 1_024
    public init() {}

    public func fetchSpot(_ pair: SpotPair) async throws -> Decimal {
        let data = try await Self.get(URL(string: "https://api.kraken.com/0/public/Ticker?pair=\(pair.krakenCode)")!)
        return try Self.parseKraken(data)
    }

    public func fetchFX() async throws -> FXRateTable {
        let symbols = RatesPolicy.supportedCurrencies.filter { $0 != "USD" && $0 != "EUR" }
        var parts = URLComponents(string: "https://api.frankfurter.dev/v2/rates")!
        parts.queryItems = [
            URLQueryItem(name: "base", value: "USD"),
            URLQueryItem(name: "quotes", value: symbols.joined(separator: ",")),
        ]
        let data = try await Self.get(parts.url!)
        return try Self.parseFrankfurterV2(data)
    }

    public static func parseKraken(_ data: Data) throws -> Decimal {
        let root = try JSONDecoder().decode(KrakenResponse.self, from: data)
        guard root.error.isEmpty, root.result.count == 1,
              let raw = root.result.values.first?.c.first,
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN, value > 0
        else { throw RatesFetchError.invalidResponse }
        return value
    }

    public static func parseFrankfurterV2(_ data: Data) throws -> FXRateTable {
        let rows = try JSONDecoder().decode([FrankfurterV2Rate].self, from: data)
        var rates: [String: Decimal] = [:]
        var dates: [String: String] = [:]
        for row in rows {
            guard row.base == "USD", row.date.count == 10,
                  !row.rate.isNaN, row.rate > 0
            else { continue }
            if dates[row.quote].map({ $0 >= row.date }) == true { continue }
            rates[row.quote] = row.rate
            dates[row.quote] = row.date
        }
        guard !rates.isEmpty else { throw RatesFetchError.invalidResponse }
        return FXRateTable(rates: rates, referenceDates: dates)
    }

    private static func get(_ url: URL) async throws -> Data {
        // Use Vapor's existing cross-platform HTTP transport. It returns the response
        // head before collecting the body, with backpressure and a whole-request deadline.
        var request = HTTPClientRequest(url: url.absoluteString)
        request.headers.add(name: "User-Agent", value: "NexaWalRates/1")
        let response = try await HTTPClient.shared.execute(request, timeout: .seconds(4))
        return try await readBounded(response)
    }

    static func readBounded(_ response: HTTPClientResponse) async throws -> Data {
        guard response.status == .ok else { throw RatesFetchError.invalidResponse }
        if let rawLength = response.headers.first(name: "Content-Length") {
            guard let length = Int(rawLength), length >= 0, length <= maximumResponseBytes
            else { throw RatesFetchError.invalidResponse }
        }
        // Also covers chunked/missing/incorrect lengths. Stop reading at the cap rather
        // than allocating the complete upstream response and checking its size afterwards.
        let body = try await response.body.collect(upTo: maximumResponseBytes)
        return Data(body.readableBytesView)
    }
}

public enum RatesFetchError: Error {
    case invalidResponse
}

private struct KrakenResponse: Decodable {
    let error: [String]
    let result: [String: KrakenTicker]
}

private struct KrakenTicker: Decodable {
    let c: [String]
}

private struct FrankfurterV2Rate: Decodable {
    let base: String
    let quote: String
    let date: String
    let rate: Decimal
}
