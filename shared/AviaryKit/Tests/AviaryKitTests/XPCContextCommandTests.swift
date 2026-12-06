import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 20 (amendments C46, C47): `StartRunRequest.mcpAllow`, the key
/// `run.agent.mcp.allow`, `typeContextCommand` and the suggestion id `passedActMark`.
final class XPCContextCommandTests: XCTestCase {
    func testMcpAllowIsNilWhenNotGivenAndRoundTrips() throws {
        let old = Data(
            #"{"agentId":"claude-code","projectRoot":"/p","workingFolder":"/p","columns":80,"rows":24,"term":"xterm-256color","environment":{},"arguments":[],"stdin":"tty","stdout":"tty","stderr":"tty"}"#
                .utf8)
        let decoded = try JSONDecoder().decode(StartRunRequest.self, from: old)
        XCTAssertNil(decoded.mcpAllow)
        for list in [["github", "my_db-2"], []] {
            let request = StartRunRequest(
                agentId: "claude-code", projectRoot: "/p", workingFolder: "/p", mcpAllow: list)
            let again = try JSONDecoder().decode(
                StartRunRequest.self, from: try JSONEncoder().encode(request))
            XCTAssertEqual(again.mcpAllow, list)
        }
    }

    func testTheMcpKeyIsASavableListThatKeepsAnEmptyList() {
        let key = RunSettingKey.agentMcpAllow
        XCTAssertEqual(key.rawValue, "run.agent.mcp.allow")
        XCTAssertTrue(key.isSavable)
        XCTAssertTrue(key.isList)
        XCTAssertTrue(key.keepsEmptyList)
    }

    func testTheMcpNameRule() {
        for good in [
            "a", "github", "my_server", "Server-2", "_", String(repeating: "z", count: 64),
        ] {
            XCTAssertTrue(ProjectSettingLimits.isMcpServerName(good), good)
        }
        for bad in [
            "", " ", "git.hub", "a b", "caf\u{00E9}", "a/b", "a\u{0}", "\u{FF41}", "a\nb",
            String(repeating: "z", count: 65),
        ] {
            XCTAssertFalse(ProjectSettingLimits.isMcpServerName(bad), bad.debugDescription)
        }
        XCTAssertEqual(ProjectSettingLimits.maxMcpServers, 32)
        XCTAssertEqual(ProjectSettingLimits.maxMcpNameBytes, 64)
    }

    func testTheContextCommandIsAClosedList() throws {
        XCTAssertEqual(ContextCommand.allCases.map(\.rawValue), ["compact", "clear"])
        let request = TypeContextCommandRequest(runId: "run-1", command: .clear)
        XCTAssertEqual(
            try JSONDecoder().decode(
                TypeContextCommandRequest.self, from: try JSONEncoder().encode(request)),
            request)
        for bad in ["/compact", "compact\n", "Compact", "rm -rf /", ""] {
            let text = #"{"runId":"run-1","command":"# + "\(bad.debugDescription)}"
            XCTAssertThrowsError(
                try JSONDecoder().decode(TypeContextCommandRequest.self, from: Data(text.utf8)),
                bad.debugDescription)
        }
        let reply = TypeContextCommandReply(typed: false, reason: "a turn is open")
        XCTAssertEqual(
            try JSONDecoder().decode(
                TypeContextCommandReply.self, from: try JSONEncoder().encode(reply)),
            reply)
    }

    func testTypeContextCommandRoundTripsOverXPC() async throws {
        let daemon = FakeDaemon()
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        let connection = DaemonConnection(endpoint: listener.endpoint, policy: .debug())
        defer {
            connection.close()
            listener.invalidate()
        }
        let reply = try await connection.typeContextCommand(
            TypeContextCommandRequest(runId: "run-1", command: .compact))
        XCTAssertEqual(reply, TypeContextCommandReply(typed: false, reason: "not built"))
    }

    func testPassedActMarkIsADaemonActOnly() {
        XCTAssertEqual(SuggestionID.passedActMark.rawValue, "passedActMark")
        XCTAssertEqual(SuggestionID.passedActMark.domain, .context)
        // Amendment C69: the model pick at start is the daemon's act too.
        XCTAssertEqual(
            SuggestionID.allCases.filter(\.isDaemonAct), [.passedActMark, .modelAtStart])
    }
}
