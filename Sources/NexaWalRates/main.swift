import Foundation
import Logging
import RatesCore
import Vapor

@main
enum NexaWalRates {
    static func main() async throws {
        var environment = try Environment.detect()
        try LoggingSystem.bootstrap(from: &environment)
        let app = try await Application.make(environment)
        app.http.server.configuration.hostname = "0.0.0.0"
        app.http.server.configuration.port = Int(Environment.get("PORT") ?? "8080") ?? 8080

        let path = Environment.get("RATE_SNAPSHOT_PATH") ?? "./data/rates.json"
        let cache = RatesCache(file: URL(fileURLWithPath: path))
        let provider = UpstreamRatesProvider()

        app.get("healthz") { _ in "ok" }
        app.get("v1", "rates", "XMR", ":quote") { request async throws -> Response in
            let currency = request.parameters.get("quote", as: String.self)?.uppercased() ?? ""
            guard RatesPolicy.supportedCurrencies.contains(currency) else {
                throw Abort(.notFound)
            }
            guard let quote = await cache.quote(for: currency, provider: provider) else {
                throw Abort(.serviceUnavailable, reason: "No current rate")
            }
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            let response = Response(status: .ok)
            try response.content.encode(quote)
            let nextSpotRefreshMs = quote.checkedAtMs + RatesPolicy.spotRefreshMs
            let remainingCacheMs = min(quote.expiresAtMs, nextSpotRefreshMs) - now
            response.headers.replaceOrAdd(
                name: .cacheControl,
                value: "public, max-age=\(min(60, max(0, remainingCacheMs / 1_000)))"
            )
            return response
        }

        app.get("v1", "rates", "XMR") { _ async throws -> Response in
            let quotes = await cache.snapshot(provider: provider)
            guard !quotes.isEmpty else {
                throw Abort(.serviceUnavailable, reason: "No current rates")
            }
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            let earliestExpiry = quotes.values.map(\.expiresAtMs).min() ?? now
            let remainingCacheMs = earliestExpiry - now
            let response = Response(status: .ok)
            try response.content.encode(quotes)
            response.headers.replaceOrAdd(
                name: .cacheControl,
                value: "public, max-age=\(min(60, max(0, remainingCacheMs / 1_000)))"
            )
            return response
        }

        do {
            try await app.execute()
        } catch {
            // Also release event loops and services when startup/execution fails.
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
