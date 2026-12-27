import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 33: the MCP server rows and the mode `agent-mcp`.
final class McpTypesTests: XCTestCase {
    private func decodeReply(_ json: String) throws -> McpServersReply {
        try XPCEnvelope.decode(McpServersReply.self, from: Data(json.utf8))
    }

    func testARowRoundTrips() throws {
        let reply = McpServersReply(servers: [
            McpServerRow(
                name: "github", source: .claudeUser, transport: .http, way: .connect,
                hosts: ["api.github.com"], hasSecret: true),
            McpServerRow(name: "files", source: .project, transport: .stdio, way: .off),
        ])
        let data = try XPCEnvelope.encode(reply)
        XCTAssertEqual(try XPCEnvelope.decode(McpServersReply.self, from: data), reply)
        XCTAssertEqual(reply.servers.map(\.id), ["claude-user/github", "project/files"])
    }

    /// A reply of the first form, without hosts and the secret flag, still decodes.
    func testAnOldReplyDecodes() throws {
        let reply = try decodeReply(
            #"{"servers": [{"name": "linear", "source": "codex-user", "transport": "sse", "#
                + #""way": "copy"}]}"#)
        XCTAssertEqual(
            reply.servers,
            [McpServerRow(name: "linear", source: .codexUser, transport: .sse, way: .copy)])
        XCTAssertFalse(reply.servers[0].hasSecret)
        XCTAssertEqual(try decodeReply("{}").servers, [])
    }

    /// A way or transport this version does not know reads as absent; the row stays.
    func testAnUnknownWayReadsAsAbsent() throws {
        let reply = try decodeReply(
            #"{"servers": [{"name": "github", "source": "project", "transport": "websocket", "#
                + #""way": "tunnel", "hosts": [], "hasSecret": false}]}"#)
        XCTAssertEqual(reply.servers.count, 1)
        XCTAssertNil(reply.servers[0].way)
        XCTAssertNil(reply.servers[0].transport)
        XCTAssertEqual(reply.servers[0].name, "github")
    }

    /// A row carries a flag, never a secret value: the encoded row has no other field.
    func testARowCarriesNoSecretValue() throws {
        let row = McpServerRow(
            name: "github", source: .project, transport: .http, way: .connect, hasSecret: true)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XPCEnvelope.encode(row)) as? [String: Any])
        XCTAssertEqual(
            Set(object.keys), ["name", "source", "transport", "way", "hosts", "hasSecret"])
    }

    func testABadRowIsRefused() throws {
        for row in [
            #"{"name": "has space", "source": "project"}"#,
            #"{"name": "", "source": "project"}"#,
            #"{"name": "github", "source": "mac"}"#,
            #"{"name": "github", "source": "project", "hosts": ["http://a.com"]}"#,
        ] {
            XCTAssertThrowsError(try decodeReply(#"{"servers": ["# + row + "]}"), row)
        }
        let hosts = (0...McpLimits.maxHosts).map { "\"h\($0).example.com\"" }
            .joined(separator: ", ")
        XCTAssertThrowsError(
            try decodeReply(
                #"{"servers": [{"name": "a", "source": "project", "hosts": ["# + hosts + "]}]}"))
        let rows = (0...McpLimits.maxRows).map { #"{"name": "s\#($0)", "source": "project"}"# }
            .joined(separator: ", ")
        XCTAssertThrowsError(try decodeReply(#"{"servers": ["# + rows + "]}"))
    }

    func testRequestsAreChecked() throws {
        XCTAssertNoThrow(try McpServersRequest().validate())
        XCTAssertNoThrow(try McpServersRequest(projectRoot: "/Users/test/web").validate())
        XCTAssertThrowsError(try McpServersRequest(projectRoot: "relative").validate())
        XCTAssertNoThrow(try SetMcpServerWayRequest(name: "github", way: .connect).validate())
        XCTAssertThrowsError(try SetMcpServerWayRequest(name: "a.b", way: .off).validate())
        XCTAssertThrowsError(
            try SetMcpServerWayRequest(name: "github", way: .off, projectRoot: "x").validate())
        // A request with an unknown way does not decode.
        XCTAssertThrowsError(
            try XPCEnvelope.decode(
                SetMcpServerWayRequest.self, from: Data(#"{"name": "a", "way": "tunnel"}"#.utf8)))
    }

    func testTheModeAgentMcp() throws {
        XCTAssertEqual(NetworkMode(rawValue: "agent-mcp"), .agentMcp)
        XCTAssertEqual(NetworkMode.agentMcp.rawValue, "agent-mcp")
    }
}

final class McpSourceTypesTests: XCTestCase {
    func testAnOldStoredValueOfASourceIsStillRead() throws {
        let decoded = try JSONDecoder().decode(
            [McpServerSource].self, from: Data(#"["project","claude-user","codex-user"]"#.utf8))
        XCTAssertEqual(decoded, [.project, .claudeUser, .codexUser])
    }

    /// A reply of an older form, without sources, still decodes.
    func testAReplyWithoutSourcesIsRead() throws {
        let reply = try JSONDecoder().decode(
            McpServersReply.self, from: Data(#"{"servers":[],"notes":[]}"#.utf8))
        XCTAssertTrue(reply.sources.isEmpty)
    }

    /// Security negative test: a source that is not a plain id is refused.
    func testAnUnsafeSourceIsRefused() {
        for source in ["", "a b", "A", "../x", "a\u{1b}[31m", String(repeating: "a", count: 65)] {
            let row = McpServerRow(
                name: "x", source: McpServerSource(rawValue: source), transport: .stdio, way: .off)
            XCTAssertThrowsError(
                try JSONDecoder().decode(McpServerRow.self, from: JSONEncoder().encode(row)))
        }
    }
}
