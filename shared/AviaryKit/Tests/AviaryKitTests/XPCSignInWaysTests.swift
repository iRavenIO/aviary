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

    /// Protocol 24 (premium plan ruling G5): the link setup, the request's link and a way's note.
    func testTheLinkSetupTheLinkRequestAndTheNoteRoundTrip() throws {
        try roundTrip(
            SignInWaySetup.hostKeychain(
                service: "Claude Code-credentials", tokenPrefix: "sk-ant-oat01-"))
        try roundTrip(SignInWaysRequest(agentId: "claude-code", link: "claude-code-mac"))
        let way = SignInWay(
            credential: "anthropic", id: "claude-code-mac", title: "Claude Code on this Mac",
            setup: .hostKeychain(service: "Claude Code-credentials", tokenPrefix: "sk-"),
            slot: "anthropic-claude-code-mac", header: "authorization", format: "Bearer {secret}",
            hosts: ["api.anthropic.com"], state: .stored,
            note: "Open Claude Code on this Mac once, then try again.")
        try roundTrip(SignInWaysReply(ways: [way], current: "claude-code-mac"))
        let text = #"{"kind":"hostKeychain","service":"s","tokenPrefix":"t"}"#
        XCTAssertEqual(
            try JSONDecoder().decode(SignInWaySetup.self, from: Data(text.utf8)),
            .hostKeychain(service: "s", tokenPrefix: "t"))
        // F4: a sign-in file way has its own kind, and is a link way like a Keychain item.
        try roundTrip(SignInWaySetup.hostFile(path: "~/.codex/auth.json", tokenPrefix: "eyJ"))
        let file = #"{"kind":"hostFile","path":"~/.codex/auth.json","tokenPrefix":"eyJ"}"#
        XCTAssertEqual(
            try JSONDecoder().decode(SignInWaySetup.self, from: Data(file.utf8)),
            .hostFile(path: "~/.codex/auth.json", tokenPrefix: "eyJ"))
        XCTAssertTrue(SignInWaySetup.hostFile(path: "p", tokenPrefix: "t").isLink)
        XCTAssertTrue(SignInWaySetup.hostKeychain(service: "s", tokenPrefix: "t").isLink)
        XCTAssertFalse(SignInWaySetup.paste.isLink)
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                SignInWaySetup.self, from: Data(#"{"kind":"hostFile","tokenPrefix":"t"}"#.utf8)))
        // A request and a way without the new fields still decode.
        XCTAssertEqual(
            try JSONDecoder().decode(
                SignInWaysRequest.self, from: Data(#"{"agentId":"a"}"#.utf8)),
            SignInWaysRequest(agentId: "a"))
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
