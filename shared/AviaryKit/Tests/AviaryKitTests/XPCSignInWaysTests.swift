import Foundation
import XCTest

@testable import AviaryKit

/// Wave 14, protocol 21: the types of `signInWays`.
final class XPCSignInWaysTests: XCTestCase {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(T.self, from: data), value)
    }

    func testTheRequestAndTheSetupRoundTrip() throws {
        try roundTrip(SignInWaysRequest(agentId: "claude-code"))
        try roundTrip(SignInWaySetup.paste)
        try roundTrip(
            SignInWaySetup.hostCommand(argv: ["claude", "setup-token"], tokenPrefix: "sk-"))
    }

    func testTheSetupIsAnObjectWithAKind() throws {
        let paste =
            try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(SignInWaySetup.paste)) as? [String: String]
        XCTAssertEqual(paste, ["kind": "paste"])
        let text = #"{"kind":"hostCommand","argv":["a"],"tokenPrefix":"t"}"#
        XCTAssertEqual(
            try JSONDecoder().decode(SignInWaySetup.self, from: Data(text.utf8)),
            .hostCommand(argv: ["a"], tokenPrefix: "t"))
        XCTAssertThrowsError(
            try JSONDecoder().decode(SignInWaySetup.self, from: Data(#"{"kind":"x"}"#.utf8)))
    }

    func testTheReplyRoundTripsWithEveryState() throws {
        let ways = [SignInWayState.stored, .storedInOldSlot, .empty].enumerated().map {
            SignInWay(
                credential: "anthropic", id: "way\($0.offset)", title: "Way", hint: nil,
                setup: .paste, slot: "anthropic-way\($0.offset)", header: "x-api-key",
                format: "{secret}", hosts: ["api.anthropic.com"], state: $0.element)
        }
        try roundTrip(SignInWaysReply(ways: ways, current: "way0"))
        try roundTrip(SignInWaysReply(ways: [], current: nil))
    }

    func testSignInWaysRoundTripsOverXPC() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let reply = try await connection.signInWays(SignInWaysRequest(agentId: "claude-code"))
        XCTAssertEqual(reply, SignInWaysReply(ways: []))
    }
}
