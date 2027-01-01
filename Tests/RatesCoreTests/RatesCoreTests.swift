import Foundation
import RatesCore
import XCTest

private actor StubProvider: RatesProvider {
    private let failSpot: Bool
    private let failFX: Bool
    private let delay: Duration
    private var usdCalls = 0
    private var eurCalls = 0
    private var fxCalls = 0

    init(failSpot: Bool = false, failFX: Bool = false, delay: Duration = .zero) {
        self.failSpot = failSpot
        self.failFX = failFX
        self.delay = delay
    }

    func fetchSpot(_ pair: SpotPair) async throws -> Decimal {
        if pair == .usd { usdCalls += 1 } else { eurCalls += 1 }
        if delay > .zero { try await Task.sleep(for: delay) }
        if failSpot { throw RatesFetchError.invalidResponse }
        return pair == .usd ? Decimal(320) : Decimal(270)
    }

    func fetchFX() async throws -> FXRateTable {
        fxCalls += 1
        if failFX { throw RatesFetchError.invalidResponse }
        return FXRateTable(
            rates: ["GBP": Decimal(string: "0.75")!, "JPY": Decimal(150)],
            referenceDates: ["GBP": "2026-10-02", "JPY": "2026-10-02"]
        )
    }

    func counts() -> (usd: Int, eur: Int, fx: Int) {
        (usdCalls, eurCalls, fxCalls)
    }
}

final class RatesCoreTests: XCTestCase {
    private func timestamp(_ value: String) -> Int64 {
        Int64(ISO8601DateFormatter().date(from: value)!.timeIntervalSince1970 * 1_000)
    }

    private func temporaryFile() -> (directory: URL, file: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (directory, directory.appendingPathComponent("rates.json"))
    }

    func testOnDemandDependenciesAndIndependentRefreshIntervals() async throws {
        let location = temporaryFile()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let start = timestamp("2026-10-02T16:00:00Z") // Friday, after Berlin publication
        let provider = StubProvider()
        let cache = RatesCache(file: location.file, clock: { start })

        let usd = await cache.quote(for: "USD", provider: provider)
        XCTAssertEqual(usd?.fiatPerXmr, "320")
        let firstCounts = await provider.counts()
        XCTAssertEqual(firstCounts.usd, 1)
        XCTAssertEqual(firstCounts.fx, 0)

        let gbp = await cache.quote(for: "GBP", provider: provider)
        XCTAssertEqual(gbp?.fiatPerXmr, "240")
        XCTAssertEqual(gbp?.fxReferenceDate, "2026-10-02")
        let jpy = await cache.quote(for: "JPY", provider: provider)
        XCTAssertEqual(jpy?.fiatPerXmr, "48000")
        let eur = await cache.quote(for: "EUR", provider: provider)
        XCTAssertEqual(eur?.fiatPerXmr, "270")
        let initialCounts = await provider.counts()
        XCTAssertEqual(initialCounts.usd, 1)
        XCTAssertEqual(initialCounts.eur, 1)
        XCTAssertEqual(initialCounts.fx, 1)

        // Reloading the persisted cache preserves the original fetch timestamps.
        let afterSixMinutes = RatesCache(
            file: location.file, clock: { start + RatesPolicy.spotRefreshMs + 1 }
        )
        _ = await afterSixMinutes.quote(for: "GBP", provider: provider)
        let laterCounts = await provider.counts()
        XCTAssertEqual(laterCounts.usd, 2)
        XCTAssertEqual(laterCounts.fx, 1)

        let weekendTime = timestamp("2026-10-04T16:00:00Z")
        let weekend = RatesCache(file: location.file, clock: { weekendTime })
        _ = await weekend.quote(for: "GBP", provider: provider)
        let weekendCounts = await provider.counts()
        XCTAssertEqual(weekendCounts.fx, 1)

        let mondayTime = timestamp("2026-10-05T16:00:01Z")
        let afterMondayPublication = RatesCache(file: location.file, clock: { mondayTime })
        _ = await afterMondayPublication.quote(for: "GBP", provider: provider)
        let finalCounts = await provider.counts()
        XCTAssertEqual(finalCounts.fx, 2)
    }

    func testSnapshotReturnsAvailableQuotesAndSharesUnderlyingFetches() async throws {
        let location = temporaryFile()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let start = timestamp("2026-10-02T16:00:00Z")
        let provider = StubProvider()
        let cache = RatesCache(file: location.file, clock: { start })

        let snapshot = await cache.snapshot(provider: provider)

        XCTAssertEqual(snapshot["USD"]?.fiatPerXmr, "320")
        XCTAssertEqual(snapshot["EUR"]?.fiatPerXmr, "270")
        XCTAssertEqual(snapshot["GBP"]?.fiatPerXmr, "240")
        XCTAssertEqual(snapshot["JPY"]?.fiatPerXmr, "48000")
        let counts = await provider.counts()
        XCTAssertEqual(counts.usd, 1)
        XCTAssertEqual(counts.eur, 1)
        XCTAssertEqual(counts.fx, 1)
    }

    func testFXRefreshScheduleBeforePublicationWeekendAndDST() {
        XCTAssertEqual(
            RatesPolicy.nextFXRefreshMs(after: timestamp("2026-10-02T10:00:00Z")),
            timestamp("2026-10-02T16:00:00Z"),
            "a cold fetch before publication must recheck on the same working day"
        )
        XCTAssertEqual(
            RatesPolicy.nextFXRefreshMs(after: timestamp("2026-10-02T16:00:00Z")),
            timestamp("2026-10-05T16:00:00Z"),
            "Friday's snapshot remains current over the weekend"
        )
        XCTAssertEqual(
            RatesPolicy.nextFXRefreshMs(after: timestamp("2026-10-23T16:00:00Z")),
            timestamp("2026-10-26T17:00:00Z"),
            "the next publication window follows Berlin's DST change"
        )
    }

    func testFXColdFetchBeforePublicationRechecksAfterwards() async {
        let location = temporaryFile()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let provider = StubProvider()
        let morningTime = timestamp("2026-10-02T10:00:00Z")
        let morning = RatesCache(file: location.file, clock: { morningTime })
        let morningQuote = await morning.quote(for: "GBP", provider: provider)
        XCTAssertNotNil(morningQuote)
        let beforeTime = timestamp("2026-10-02T15:59:59Z")
        let beforeWindow = RatesCache(file: location.file, clock: { beforeTime })
        let beforeQuote = await beforeWindow.quote(for: "GBP", provider: provider)
        XCTAssertNotNil(beforeQuote)
        let beforeCounts = await provider.counts()
        XCTAssertEqual(beforeCounts.fx, 1)
        let afterTime = timestamp("2026-10-02T16:00:01Z")
        let afterWindow = RatesCache(file: location.file, clock: { afterTime })
        let afterQuote = await afterWindow.quote(for: "GBP", provider: provider)
        XCTAssertNotNil(afterQuote)
        let afterCounts = await provider.counts()
        XCTAssertEqual(afterCounts.fx, 2)
    }

    func testFXFailureGraceStartsAfterNextPublicationWindow() async {
        let location = temporaryFile()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let start = timestamp("2026-10-02T16:00:00Z")
        let working = StubProvider()
        let warm = RatesCache(file: location.file, clock: { start })
        let initial = await warm.quote(for: "GBP", provider: working)
        XCTAssertNotNil(initial)

        let failing = StubProvider(failFX: true)
        let mondayTime = timestamp("2026-10-05T16:00:01Z")
        let afterPublication = RatesCache(file: location.file, clock: { mondayTime })
        let fallback = await afterPublication.quote(for: "GBP", provider: failing)
        XCTAssertNotNil(fallback)
        let tuesdayTime = timestamp("2026-10-06T16:00:00Z")
        let expired = RatesCache(file: location.file, clock: { tuesdayTime })
        let unavailable = await expired.quote(for: "GBP", provider: failing)
        XCTAssertNil(unavailable)
    }

    func testFailedRefreshUsesSpotOnlyUntilThirtyMinutes() async throws {
        let location = temporaryFile()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let start: Int64 = 1_000_000
        let warm = RatesCache(file: location.file, clock: { start })
        let working = StubProvider()
        let initial = await warm.quote(for: "USD", provider: working)
        XCTAssertNotNil(initial)

        let failing = StubProvider(failSpot: true)
        let stale = RatesCache(
            file: location.file, clock: { start + RatesPolicy.spotRefreshMs + 1 }
        )
        let fallback = await stale.quote(for: "USD", provider: failing)
        XCTAssertEqual(fallback?.checkedAtMs, start)
        XCTAssertEqual(fallback?.expiresAtMs, start + RatesPolicy.spotMaxAgeMs)
        let fallbackAgain = await stale.quote(for: "USD", provider: failing)
        XCTAssertNotNil(fallbackAgain)
        let failedCounts = await failing.counts()
        XCTAssertEqual(failedCounts.usd, 1, "failed upstream requests should be briefly backstopped")

        let expired = RatesCache(
            file: location.file, clock: { start + RatesPolicy.spotMaxAgeMs }
        )
        let unavailable = await expired.quote(for: "USD", provider: failing)
        XCTAssertNil(unavailable)
    }

    func testConcurrentRequestsShareOneUpstreamFetch() async throws {
        let location = temporaryFile()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let cache = RatesCache(file: location.file, clock: { 1_000_000 })
        let provider = StubProvider(delay: .milliseconds(100))
        await withTaskGroup(of: RateQuote?.self) { group in
            for _ in 0..<10 {
                group.addTask { await cache.quote(for: "USD", provider: provider) }
            }
            for await quote in group {
                XCTAssertEqual(quote?.fiatPerXmr, "320")
            }
        }
        let counts = await provider.counts()
        XCTAssertEqual(counts.usd, 1)
    }

    func testProviderParsesAndRejectsBadPrices() throws {
        let kraken = Data(#"{"error":[],"result":{"XXMRZUSD":{"c":["321.45","1"]}}}"#.utf8)
        XCTAssertEqual(try UpstreamRatesProvider.parseKraken(kraken), Decimal(string: "321.45"))
        let bad = Data(#"{"error":[],"result":{"XXMRZUSD":{"c":["0","1"]}}}"#.utf8)
        XCTAssertThrowsError(try UpstreamRatesProvider.parseKraken(bad))
        let fx = Data(#"[{"date":"2026-10-02","base":"USD","quote":"GBP","rate":0.74}]"#.utf8)
        let parsedFX = try UpstreamRatesProvider.parseFrankfurterV2(fx)
        XCTAssertEqual(parsedFX.rates["GBP"], Decimal(string: "0.74"))
        XCTAssertEqual(parsedFX.referenceDates["GBP"], "2026-10-02")
        let wrongBase = Data(#"[{"date":"2026-10-02","base":"EUR","quote":"GBP","rate":0.74}]"#.utf8)
        XCTAssertThrowsError(try UpstreamRatesProvider.parseFrankfurterV2(wrongBase))
    }
}
