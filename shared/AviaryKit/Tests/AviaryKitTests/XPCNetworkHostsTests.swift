import Foundation
import XCTest

@testable import AviaryKit

// The `host` filter of `allEvents` and the `networkHosts` call (amendment C67, protocol 30).
final class XPCNetworkHostsTests: XCTestCase {
    func testAnOldAllEventsRequestWithoutHostDecodes() throws {
        let old = Data(#"{"networkOnly":true,"limit":20,"totals":false}"#.utf8)
        let request = try JSONDecoder().decode(AllEventsRequest.self, from: old)
        XCTAssertNil(request.host)
        XCTAssertNil(request.violation)
        let full = AllEventsRequest(networkOnly: true, limit: 50, host: "api.anthropic.com")
        let data = try XPCEnvelope.encode(full)
        XCTAssertEqual(try XPCEnvelope.decode(AllEventsRequest.self, from: data), full)
    }

    func testHostFilterLimits() {
        let longest = String(repeating: "a", count: AllEventsRequest.maxHostBytes)
        XCTAssertNil(AllEventsRequest(host: longest).violation)
        let secret = "secret-value-" + longest
        for host in [secret, "", "a b", "a\nb", "a\u{7F}"] {
            let violation = AllEventsRequest(host: host).violation
            XCTAssertNotNil(violation, host)
            XCTAssertFalse(violation?.message.contains("secret-value") ?? true)
        }
    }

    func testNetworkHostsRequestLimits() {
        XCTAssertNil(NetworkHostsRequest().violation)
        XCTAssertEqual(NetworkHostsRequest().limit, 20)
        for limit in [0, -1, NetworkHostsRequest.maxLimit + 1, Int.max] {
            XCTAssertNotNil(NetworkHostsRequest(limit: limit).violation, "\(limit)")
        }
        XCTAssertNil(NetworkHostsRequest(limit: NetworkHostsRequest.maxLimit).violation)
        XCTAssertNotNil(NetworkHostsRequest(from: 10, to: 9).violation)
        XCTAssertNotNil(NetworkHostsRequest(from: -1).violation)
        XCTAssertNotNil(NetworkHostsRequest(agentId: "").violation)
        XCTAssertNotNil(NetworkHostsRequest(projectId: "a\nb").violation)
        XCTAssertNotNil(NetworkHostsRequest(cursor: "").violation)
        let long = String(repeating: "c", count: NetworkHostsRequest.maxCursorBytes + 1)
        XCTAssertNotNil(NetworkHostsRequest(cursor: long).violation)
    }

    func testPageWithoutOptionalFieldsDecodes() throws {
        let data = Data(#"{"rows":[]}"#.utf8)
        let page = try JSONDecoder().decode(NetworkHostsPage.self, from: data)
        XCTAssertEqual(page.rows, [])
        XCTAssertNil(page.nextCursor)
        XCTAssertNil(page.unplacedBlocked)
    }

    func testRoundTripsThroughTheConnection() async throws {
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { FakeDaemon() }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let page = try await connection.networkHosts(NetworkHostsRequest())
        XCTAssertEqual(page.rows.map(\.host), ["api.example.com"])
        XCTAssertEqual(page.rows.first?.buckets.count, NetworkHostSummary.bucketCount)
        XCTAssertEqual(page.nextCursor, "next")
        XCTAssertEqual(page.unplacedBlocked, 0)
        do {
            _ = try await connection.networkHosts(NetworkHostsRequest(limit: 0))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .invalidState)
        }
    }
}
