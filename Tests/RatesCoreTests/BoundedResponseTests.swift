import Foundation
import AsyncHTTPClient
import Vapor
import XCTest
@testable import RatesCore

private actor ChunkSource {
    var reads = 0
    let count: Int
    let size: Int
    init(count: Int, size: Int) { self.count = count; self.size = size }
    func next() -> ByteBuffer? {
        reads += 1
        guard reads <= count else { return nil }
        return ByteBuffer(bytes: repeatElement(UInt8(65), count: size))
    }
}

private struct Chunks: AsyncSequence, Sendable {
    typealias Element = ByteBuffer
    let source: ChunkSource
    struct AsyncIterator: AsyncIteratorProtocol {
        let source: ChunkSource
        mutating func next() async throws -> ByteBuffer? {
            try Task.checkCancellation()
            return await source.next()
        }
    }
    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(source: source) }
}

final class BoundedResponseTests: XCTestCase {
    func testOversizedDeclaredLengthIsRejectedWithoutReadingBody() async {
        let source = ChunkSource(count: 100, size: 65_536)
        let response = HTTPClientResponse(headers: ["Content-Length": "131073"],
            body: .stream(Chunks(source: source)))
        do {
            _ = try await UpstreamRatesProvider.readBounded(response)
            XCTFail("oversized response accepted")
        } catch {}
        let reads = await source.reads
        XCTAssertEqual(reads, 0)
    }

    func testChunkedAndUnderstatedResponsesStopAtTheLimit() async {
        for headers: HTTPHeaders in [[:], ["Content-Length": "1"]] {
            let source = ChunkSource(count: 100, size: 65_536)
            let response = HTTPClientResponse(headers: headers, body: .stream(Chunks(source: source)))
            do {
                _ = try await UpstreamRatesProvider.readBounded(response)
                XCTFail("oversized response accepted")
            } catch {}
            let reads = await source.reads
            XCTAssertEqual(reads, 3, "must stop at the first overflowing chunk, not read the whole response")
        }
    }

    func testExactLimitIsAccepted() async throws {
        let source = ChunkSource(count: 2, size: 65_536)
        let response = HTTPClientResponse(body: .stream(Chunks(source: source)))
        let data = try await UpstreamRatesProvider.readBounded(response)
        XCTAssertEqual(data.count, UpstreamRatesProvider.maximumResponseBytes)
    }

    func testHTTPFailureDoesNotReadTheBody() async {
        let source = ChunkSource(count: 100, size: 65_536)
        let response = HTTPClientResponse(status: .serviceUnavailable, body: .stream(Chunks(source: source)))
        do {
            _ = try await UpstreamRatesProvider.readBounded(response)
            XCTFail("HTTP failure accepted")
        } catch {}
        let reads = await source.reads
        XCTAssertEqual(reads, 0)
    }

    func testSmallResponseRemainsCompatibleWithPriceParser() async throws {
        let payload = Data(#"{"error":[],"result":{"XXMRZUSD":{"c":["321.45","1"]}}}"#.utf8)
        let response = HTTPClientResponse(body: .bytes(ByteBuffer(bytes: payload)))
        let data = try await UpstreamRatesProvider.readBounded(response)
        XCTAssertEqual(try UpstreamRatesProvider.parseKraken(data), Decimal(string: "321.45"))
    }
}
