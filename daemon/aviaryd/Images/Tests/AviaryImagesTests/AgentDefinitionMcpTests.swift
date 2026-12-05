import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// The definition's `context.mcpArgs` at launch (amendment C46): `{file}` is replaced by the
// guest path of the run's MCP server file, and the list is checked again.

@Suite struct AgentDefinitionMcpTests {
    /// Review N4: `--mcp-config` of Claude Code is variadic. The `=` form takes one value, so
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
        let context = AgentDefinition.Context(compactCommand: "/compact")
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
