import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// The definition's `context.mcpArgs` at launch: `{file}` is replaced by the
// guest path of the run's MCP server file, and the list is checked again.

@Suite struct AgentDefinitionMcpTests {
    /// `--mcp-config` of Claude Code is variadic. The `=` form takes one value, so
    /// the agent arguments after it are never read as more MCP configs.
    @Test func theBundledDefinitionNamesTheFile() throws {
        let definition = try AgentDefinition.load(contentsOf: AgentDefinitionTests.bundledURL)
        let context = try #require(definition.context)
        #expect(
            context.mcpArguments(file: "/home/agent/.aviary/mcp.json") == [
                "--strict-mcp-config", "--mcp-config=/home/agent/.aviary/mcp.json",
            ])
        #expect(context.mcpSwitches == ["--strict-mcp-config", "--mcp-config"])
    }

    @Test func theEqualsFormIsReplacedAndItsNameIsASwitch() {
        let context = AgentDefinition.Context(mcpArgs: ["--strict", "--mcp-config={file}"])
        #expect(context.mcpArguments(file: "/a/b.json") == ["--strict", "--mcp-config=/a/b.json"])
        #expect(context.mcpSwitches == ["--strict", "--mcp-config"])
    }

    @Test func noMcpArgsGivesNothing() {
        let context = AgentDefinition.Context()
        #expect(context.mcpArguments(file: "/a/b.json") == nil)
        #expect(context.mcpSwitches.isEmpty)
    }

    /// Security negative test: an unsafe list built without the parser is not passed.
    @Test func anUnsafeListIsNotPassed() {
        for args in [
            ["--mcp-config", "{file}", "$(x)"], ["{file}", "{file}"], ["--mcp-config"],
            ["--settings=/x", "{file}"], ["-x", "{file}"], ["--mcp-config", "{size}"],
            ["--mcp-config", "a{file}"], ["--a\n", "{file}"],
        ] {
            let context = AgentDefinition.Context(mcpArgs: args)
            #expect(context.mcpArguments(file: "/a/b.json") == nil, "\(args)")
        }
    }

    /// Security negative test: a file path that is not an absolute plain path is not passed.
    @Test func anUnsafeFileIsNotPassed() {
        let context = AgentDefinition.Context(mcpArgs: ["--mcp-config", "{file}"])
        for file in [
            "", "a/b.json", "-x", "/a/../b", "/a/./b", "/a b", "/a;b", "/a\nb", "/$(x)",
            "/" + String(repeating: "a", count: 64),
        ] {
            #expect(context.mcpArguments(file: file) == nil, "\(file)")
        }
    }
}

// `mcp.onMac`: a definition names a file of the fixed list, and no other.

@Suite struct AgentDefinitionMcpSourceTests {
    private static func definition(onMac: String) throws -> AgentDefinition {
        var text = try String(contentsOf: AgentDefinitionTests.bundledURL, encoding: .utf8)
        let shipped = #""onMac": { "path": "~/.claude.json", "key": "mcpServers" }"#
        #expect(text.contains(shipped))
        text = text.replacingOccurrences(of: shipped, with: "\"onMac\": \(onMac)")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-definition-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(text.utf8).write(to: url)
        return try AgentDefinition.load(contentsOf: url)
    }

    @Test func bothShippedAgentsNameTheirSource() throws {
        let claude = try AgentDefinition.load(contentsOf: AgentDefinitionTests.bundledURL)
        #expect(claude.mcpOnMac?.source.rawValue == "claude-user")
        let codex = try AgentDefinition.load(
            contentsOf: AgentDefinitionTests.bundledURL.deletingLastPathComponent()
                .appendingPathComponent("codex.json"))
        #expect(codex.mcpOnMac?.source.rawValue == "codex-user")
        #expect(codex.mcpOnMac?.path == "~/.codex/config.toml")
    }

    /// Security negative test: no other file and no other key is read.
    @Test func anyOtherFileOrKeyIsRefused() {
        for (path, key) in [
            ("~/.ssh/id_ed25519", "mcpServers"), ("~/../.claude.json", "mcpServers"),
            ("~/x/../.claude.json", "mcpServers"), ("/etc/passwd", "mcpServers"),
            ("~/.claude.json", "projects"), ("~/.claude.json", "mcp_servers"),
            ("~/.codex/config.toml", "mcpServers"), ("~/.CLAUDE.json", "mcpServers"),
        ] {
            let error = #expect(throws: AviaryError.self, "\(path) \(key)") {
                _ = try Self.definition(onMac: "{ \"path\": \"\(path)\", \"key\": \"\(key)\" }")
            }
            #expect(error?.message.contains("mcp.onMac") == true)
            #expect(error?.message.contains("passwd") == false)
        }
    }

    @Test func anUnknownKeyOfTheBlockIsRefused() {
        let error = #expect(throws: AviaryError.self) {
            _ = try Self.definition(
                onMac: #"{ "path": "~/.claude.json", "key": "mcpServers", "also": "~/.zshrc" }"#)
        }
        #expect(error?.message.contains("mcp.onMac") == true)
    }
}
