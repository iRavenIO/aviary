import Foundation
import XCTest

@testable import AviaryKit

// The request and reply types of `allEvents` (premium plan task C1, protocol 25).
final class XPCAllEventsTests: XCTestCase {
    func testDefaultsAreSoundAndRoundTrip() throws {
        let request = AllEventsRequest()
        XCTAssertNil(request.violation)
        XCTAssertEqual(request.limit, AllEventsRequest.defaultLimit)
        let full = AllEventsRequest(
            from: 1, to: 2, agentId: "claude-code", projectId: "p-1", kinds: [.net],
            networkOnly: true, limit: 10, cursor: "c", totals: true)
        let data = try XPCEnvelope.encode(full)
        XCTAssertEqual(try XPCEnvelope.decode(AllEventsRequest.self, from: data), full)
    }

    func testLimitBounds() {
        for limit in [0, -1, Int.min, AllEventsRequest.maxLimit + 1, Int.max] {
            XCTAssertNotNil(AllEventsRequest(limit: limit).violation, "\(limit)")
        }
        XCTAssertNil(AllEventsRequest(limit: 1).violation)
        XCTAssertNil(AllEventsRequest(limit: AllEventsRequest.maxLimit).violation)
    }

    func testTimeRangeMustNotBeReversedOrNegative() {
        XCTAssertNotNil(AllEventsRequest(from: 10, to: 9).violation)
        XCTAssertNotNil(AllEventsRequest(from: -1).violation)
        XCTAssertNotNil(AllEventsRequest(to: -1).violation)
        XCTAssertNil(AllEventsRequest(from: 9, to: 9).violation)
    }

    func testOverLongOrBadTextIsRefusedAndNotEchoed() {
        let long = String(repeating: "a", count: AllEventsRequest.maxIdBytes + 1)
        let secret = "secret-value-\(long)"
        for request in [
            AllEventsRequest(agentId: secret), AllEventsRequest(projectId: secret),
            AllEventsRequest(agentId: ""), AllEventsRequest(projectId: "a\nb"),
            AllEventsRequest(cursor: ""),
            AllEventsRequest(cursor: String(repeating: "c", count: 257)),
        ] {
            let violation = request.violation
            XCTAssertNotNil(violation)
            XCTAssertFalse(violation?.message.contains("secret-value") ?? true)
        }
        let many = Array(repeating: EventKind.net, count: AllEventsRequest.maxKinds + 1)
        XCTAssertNotNil(AllEventsRequest(kinds: many).violation)
    }

    func testNetworkOnlyNarrowsTheKinds() {
        XCTAssertNil(AllEventsRequest().effectiveKinds)
        XCTAssertEqual(AllEventsRequest(networkOnly: true).effectiveKinds, [.blocked, .dns, .net])
        XCTAssertEqual(
            AllEventsRequest(kinds: [.net, .tool, .net], networkOnly: true).effectiveKinds, [.net])
        XCTAssertEqual(AllEventsRequest(kinds: [.tool], networkOnly: true).effectiveKinds, [])
    }

    func testRoundTripsThroughTheConnection() async throws {
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { FakeDaemon() }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let page = try await connection.allEvents(AllEventsRequest(totals: true))
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.nextCursor, "next")
        XCTAssertEqual(page.totals?.first?.agentId, "a")
        do {
            _ = try await connection.allEvents(AllEventsRequest(limit: 0))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .invalidState)
        }
    }
}
