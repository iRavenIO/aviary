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

    func testTheProtocolVersionIsFive() {
        XCTAssertEqual(ProtocolVersion.current, 19)
    }

    func testEventBlobRequestRefusesABadNameOrId() {
        let good = EventBlobRequest(runId: run, eventId: 1, name: "requestBody")
        XCTAssertNil(good.violation)
        let bad = [
            EventBlobRequest(runId: run, eventId: 1, name: ""),
            EventBlobRequest(runId: run, eventId: 1, name: String(repeating: "a", count: 33)),
            EventBlobRequest(runId: run, eventId: 1, name: "a1"),
            EventBlobRequest(runId: run, eventId: 1, name: "a_b"),
            EventBlobRequest(runId: run, eventId: 1, name: "../x"),
            EventBlobRequest(runId: run, eventId: 1, name: "text\n"),
            EventBlobRequest(runId: run, eventId: 1, name: "tex\u{0301}t"),
            EventBlobRequest(runId: run, eventId: 0, name: "text"),
            EventBlobRequest(runId: run, eventId: -3, name: "text"),
        ]
        for request in bad {
            XCTAssertEqual(request.violation?.code, .invalidState, "\(request)")
        }
        XCTAssertNil(
            EventBlobRequest(runId: run, eventId: 1, name: String(repeating: "a", count: 32))
                .violation)
    }

    func testRunPolicyAndRemoveRuleRoundTripThroughTheConnection() async throws {
        let (listener, connection) = try make()
        defer {
            connection.close()
            listener.invalidate()
        }
        let policy = try await connection.runPolicy(RunPolicyRequest(runId: run))
        XCTAssertTrue(policy.live)
        XCTAssertEqual(policy.rules.map(\.id), ["r1"])
        XCTAssertEqual(policy.credentialSlots, ["anthropic"])
        let removed = try await connection.removeRule(RemoveRuleRequest(runId: run, ruleId: "r1"))
        XCTAssertEqual(removed.ruleId, "r1")
        do {
            _ = try await connection.runPolicy(RunPolicyRequest(runId: "unknown"))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .notFound)
        }
    }

    func testModeAndPermissionCallsRoundTripAndTheVersionIsFive() async throws {
        XCTAssertEqual(ProtocolVersion.current, 19)
        XCTAssertEqual(
            AgentPermissionMode.allCases.map(\.rawValue), ["ask", "acceptEdits", "skip"])
        let (listener, connection) = try make()
        defer {
            connection.close()
            listener.invalidate()
        }
        let mode = try await connection.setNetworkMode(
            SetNetworkModeRequest(runId: run, mode: .open))
        XCTAssertEqual(mode.mode, .open)
        let permissions = try await connection.setAgentPermissions(
            SetAgentPermissionsRequest(runId: run, mode: .skip))
        XCTAssertEqual(permissions.mode, .skip)
        XCTAssertTrue(permissions.fixedByOpenMode)
        // An unknown mode does not decode.
        let bad = Data(#"{"runId":"r","mode":"wide"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(SetNetworkModeRequest.self, from: bad))
        XCTAssertThrowsError(try JSONDecoder().decode(SetAgentPermissionsRequest.self, from: bad))
    }

    /// Protocol 12 (amendment C33): `setAgentModel` round-trips; an empty value clears, a missing
    /// one is left alone; a reply of an older daemon without the new policy keys decodes as nil.
    func testAgentModelCallRoundTripsAndOldPolicyRepliesDecode() async throws {
        XCTAssertEqual(ProtocolVersion.current, 19)
        let (listener, connection) = try make()
        defer {
            connection.close()
            listener.invalidate()
        }
        let set = try await connection.setAgentModel(
            SetAgentModelRequest(runId: run, model: "opus", effort: ""))
        XCTAssertEqual(set, SetAgentModelReply(runId: run, model: "opus", effort: nil))
        let body = try JSONEncoder().encode(SetAgentModelRequest(runId: "r", model: "m"))
        let decoded = try JSONDecoder().decode(SetAgentModelRequest.self, from: body)
        XCTAssertNil(decoded.effort)
        let old = Data(
            (#"{"live":false,"profile":"strict","networkMode":"allowlist","rules":[],"#
                + #""credentialSlots":[],"filesystemMode":"isolated","agentPermissionMode":"ask","#
                + #""agentPermissionsFixedByOpenMode":false,"networkModeChangeable":false}"#).utf8)
        let reply = try JSONDecoder().decode(RunPolicyReply.self, from: old)
        XCTAssertNil(reply.agentModel)
        XCTAssertNil(reply.agentModels)
        XCTAssertNil(reply.agentEffortLevels)
    }

    /// An older daemon sends no `destinations`: the reply still decodes, with nil.
    func testACoverageReplyWithoutDestinationsDecodes() throws {
        let old = Data(
            #"{"connections":4,"inspected":2,"metadataOnly":1,"blocked":1,"droppedIPv6Packets":3}"#
                .utf8)
        let decoded = try JSONDecoder().decode(NetworkCoverage.self, from: old)
        XCTAssertNil(decoded.destinations)
        XCTAssertEqual(decoded.connections, 4)
        let full = NetworkCoverage(
            connections: 1,
            destinations: [
                NetworkDestination(
                    address: "93.184.216.34", name: "example.com", connections: 2, bytes: 30,
                    blocked: 1),
                NetworkDestination(address: "2606:4700::1", connections: 1, bytes: 5, blocked: 0),
            ])
        let back = try JSONDecoder().decode(
            NetworkCoverage.self, from: try JSONEncoder().encode(full))
        XCTAssertEqual(back, full)
        // A reply with the field, from a newer daemon, keeps an empty list apart from nil.
        let empty = try JSONDecoder().decode(
            NetworkCoverage.self,
            from: Data(
                #"{"connections":0,"inspected":0,"metadataOnly":0,"blocked":0,"droppedIPv6Packets":0,"destinations":[]}"#
                    .utf8))
        XCTAssertEqual(empty.destinations, [])
    }

    func testEventBlobRoundTripsThroughTheConnection() async throws {
        let (listener, connection) = try make()
        defer {
            connection.close()
            listener.invalidate()
        }
        let reply = try await connection.eventBlob(
            EventBlobRequest(runId: run, eventId: 2, name: "text"))
        XCTAssertEqual(reply.data, Data([1, 2, 3]))
        XCTAssertTrue(reply.cut)
        do {
            _ = try await connection.eventBlob(
                EventBlobRequest(runId: "unknown", eventId: 1, name: "text"))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .notFound)
        }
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
