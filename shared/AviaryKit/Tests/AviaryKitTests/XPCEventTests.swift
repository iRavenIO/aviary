import Foundation
import XCTest

@testable import AviaryKit

final class XPCEventTests: XCTestCase {
    private let run = "run_01JDQ0000000000000000000AB"

    private func make() throws -> (DaemonListener, DaemonConnection) {
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { FakeDaemon() }
        listener.resume()
        return (listener, DaemonConnection(endpoint: listener.endpoint, policy: .debug()))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try XPCEnvelope.encode(value)
        XCTAssertEqual(try XPCEnvelope.decode(T.self, from: data), value)
    }

    func testRequestRoundTripAndDefaults() throws {
        let full = EventsRequest(
            runId: run, afterId: 7, limit: 50, kinds: [.net, .dns, .blocked], tail: 2000,
            refreshIds: [3, 4])
        try roundTrip(full)
        let plain = EventsRequest(runId: run)
        try roundTrip(plain)
        XCTAssertEqual(plain.limit, 500)
        XCTAssertEqual(plain.afterId, 0)
        XCTAssertNil(plain.kinds)
        XCTAssertNil(plain.tail)
        XCTAssertTrue(plain.refreshIds.isEmpty)
        XCTAssertNil(plain.violation)
        XCTAssertNil(full.violation)
    }

    func testPageAndCoverageRoundTrip() throws {
        let event = Event(
            runId: try XCTUnwrap(RunID(rawValue: run)), id: 9, ts: 1, kind: .lifecycle,
            source: .hostVM, trust: .host, summary: "Run started", status: .ok)
        try roundTrip(
            EventsPage(
                events: [event], refreshed: [event], lastId: 9, hasMore: true, state: .running))
        try roundTrip(
            NetworkCoverage(
                connections: 214, inspected: 198, metadataOnly: 14, blocked: 2,
                droppedIPv6Packets: 3))
        XCTAssertEqual(NetworkCoverage(), NetworkCoverage(connections: 0))
    }

    func testTheLimitsAreExact() {
        XCTAssertEqual(EventsRequest.maxLimit, 500)
        XCTAssertEqual(EventsRequest.maxTail, 2000)
        XCTAssertEqual(EventsRequest.maxRefreshIds, 200)
        XCTAssertNil(EventsRequest(runId: run, limit: 500).violation)
        XCTAssertNil(EventsRequest(runId: run, limit: 1).violation)
        XCTAssertNil(EventsRequest(runId: run, tail: 2000).violation)
        XCTAssertNil(EventsRequest(runId: run, refreshIds: Array(0..<200)).violation)
    }

    func testRequestsOutsideTheLimitsAreRefused() {
        let bad: [EventsRequest] = [
            EventsRequest(runId: run, limit: 0),
            EventsRequest(runId: run, limit: -1),
            EventsRequest(runId: run, limit: 501),
            EventsRequest(runId: run, afterId: -1),
            EventsRequest(runId: run, tail: 0),
            EventsRequest(runId: run, tail: -5),
            EventsRequest(runId: run, tail: 2001),
            EventsRequest(runId: run, refreshIds: Array(0..<201)),
            EventsRequest(runId: run, refreshIds: [1, 2, 1]),
            EventsRequest(runId: run, refreshIds: [-1]),
        ]
        for request in bad {
            XCTAssertEqual(request.violation?.code, .invalidState, "\(request)")
        }
    }

    func testTheProtocolVersionIsThree() {
        XCTAssertEqual(ProtocolVersion.current, 3)
    }

    func testBothCallsRoundTripThroughTheConnection() async throws {
        let (listener, connection) = try make()
        defer {
            connection.close()
            listener.invalidate()
        }
        let page = try await connection.events(EventsRequest(runId: run, afterId: 4))
        XCTAssertEqual(page.events.map(\.id), [5])
        XCTAssertEqual(page.lastId, 5)
        XCTAssertEqual(page.state, .running)
        let coverage = try await connection.networkCoverage(runId: run)
        XCTAssertEqual(coverage.droppedIPv6Packets, 3)
        XCTAssertEqual(coverage.connections, 4)
    }

    func testAnErrorComesBackTyped() async throws {
        let (listener, connection) = try make()
        defer {
            connection.close()
            listener.invalidate()
        }
        do {
            _ = try await connection.events(EventsRequest(runId: "unknown"))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .notFound)
        }
        do {
            _ = try await connection.networkCoverage(runId: "unknown")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .notFound)
        }
    }
}
