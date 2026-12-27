import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The `aviary-browser` server in the agent's configuration.
@Suite struct BrowserMcpTests {
    static let claude = AgentDefinition.Context(
        mcpArgs: ["--strict-mcp-config", "--mcp-config={file}"])
    static let oldGuest = GuestProtocol.firstBrowserProtocol - 1
    static let newGuest = GuestProtocol.firstBrowserProtocol
    static let quiet = [
        "CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS": "1",
        "CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS": "1",
    ]

    static func text(_ file: RunHomeFile?) -> String {
        String(decoding: file?.data ?? [], as: UTF8.self)
    }

    @Test func codexGetsTheServerTable() {
        let plan = BrowserMcp.plan(
            context: nil, file: nil, kept: [],
            servers: ShippedAgents.files("codex").servers, guestProtocol: Self.newGuest)
        #expect(plan.ownFile?.path == ".codex/config.toml")
        let toml = Self.text(plan.ownFile)
        #expect(toml.contains("[mcp_servers.aviary-browser]"))
        #expect(toml.contains("command = \"chrome-devtools-mcp\""))
        #expect(
            toml.contains(
                "args = [\"--browserUrl\", \"http://127.0.0.1:9222\", \"--no-usage-statistics\"]"))
        #expect(
            toml.contains(
                "env = { CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS = \"1\", "
                    + "CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS = \"1\" }"))
        #expect(plan.file == nil && plan.extraArguments.isEmpty)
    }

    @Test func desktopRunGetsUserScopeServerAndGuide() throws {
        let plan = BrowserMcp.plan(
            context: nil, file: nil, kept: [],
            guestProtocol: Self.newGuest, isDesktop: true)
        #expect(plan.extraArguments.isEmpty && plan.file == nil && plan.ownFile == nil)
        let config = plan.desktopFiles.first { $0.path == ".claude.json" }
        let json =
            try JSONSerialization.jsonObject(with: Data(config?.data ?? [])) as? [String: Any]
        let server = (json?["mcpServers"] as? [String: Any])?["aviary-browser"] as? [String: Any]
        #expect(server?["command"] as? String == "chrome-devtools-mcp")
        #expect(
            server?["args"] as? [String] == BrowserMcp.arguments)
        #expect(server?["env"] as? [String: String] == Self.quiet)
        let guide = plan.desktopFiles.first { $0.path == ".claude/CLAUDE.md" }
        #expect(Self.text(guide).hasPrefix("<!-- aviary-browser -->\n"))
        #expect(Self.text(guide).hasSuffix("<!-- /aviary-browser -->\n"))
        // The person's account file is owner-only, not world-readable.
        #expect(config?.mode == "0600" && guide?.mode == "0600")
    }

    @Test func desktopRunOnAnOldGuestGetsNothing() {
        let plan = BrowserMcp.plan(
            context: nil, file: nil, kept: [],
            guestProtocol: Self.oldGuest, isDesktop: true)
        #expect(plan.desktopFiles.isEmpty)
    }

    @Test func claudeWithoutAllowlistGetsANonStrictFile() throws {
        let plan = BrowserMcp.plan(
            context: Self.claude, file: nil, kept: [],
            guestProtocol: Self.newGuest)
        #expect(plan.extraArguments == ["--mcp-config=" + McpConfig.guestPath])
        #expect(!plan.extraArguments.contains("--strict-mcp-config"))
        let json =
            try JSONSerialization.jsonObject(with: Data(plan.file?.data ?? [])) as? [String: Any]
        let servers = json?["mcpServers"] as? [String: Any]
        let server = servers?["aviary-browser"] as? [String: Any]
        #expect(server?["command"] as? String == "chrome-devtools-mcp")
        #expect(server?["args"] as? [String] == BrowserMcp.arguments)
        #expect(server?["env"] as? [String: String] == Self.quiet)
        #expect(plan.file?.path == McpConfig.homeRelativePath)
    }

    @Test func claudeWithAllowlistKeepsItsServersAndAddsTheBrowser() throws {
        let rendered = try McpConfig.render(allow: [], projectRoot: "/nonexistent-aviary-test")
        let file = RunHomeFile(
            path: McpConfig.homeRelativePath, mode: McpConfig.fileMode, data: rendered.data)
        let plan = BrowserMcp.plan(
            context: Self.claude, file: file, kept: rendered.kept,
            guestProtocol: Self.newGuest)
        #expect(plan.extraArguments.isEmpty)
        #expect(Self.text(plan.file).contains("\"aviary-browser\""))
        _ = try JSONSerialization.jsonObject(with: Data(plan.file?.data ?? []))
    }

    @Test func aProjectServerOfTheSameNameStays() {
        let file = RunHomeFile(
            path: McpConfig.homeRelativePath, mode: McpConfig.fileMode,
            data: Array("{\"mcpServers\":{\"aviary-browser\":{\"command\":\"x\"}}}\n".utf8))
        let plan = BrowserMcp.plan(
            context: Self.claude, file: file, kept: ["aviary-browser"],
            guestProtocol: Self.newGuest)
        #expect(plan.file == file)
    }

    @Test func anOldGuestOrAnotherAgentGetsNothing() {
        let old = BrowserMcp.plan(
            context: nil, file: nil, kept: [],
            servers: ShippedAgents.files("codex").servers, guestProtocol: Self.oldGuest)
        #expect(old == BrowserMcp.Plan())
        let unknown = BrowserMcp.plan(
            context: nil, file: nil, kept: [], guestProtocol: nil)
        #expect(unknown == BrowserMcp.Plan())
        let other = BrowserMcp.plan(
            context: nil, file: nil, kept: [], guestProtocol: Self.newGuest)
        #expect(other == BrowserMcp.Plan())
    }

    @Test func theGuideNamesTheBrowserOnlyWhenThereIsOne() {
        var facts = AgentGuide.Facts(
            network: .allowList, workspaceIsCopy: true, projectPath: "/work/proj")
        #expect(!AgentGuide.text(facts).contains("aviary-browser"))
        facts.hasBrowser = true
        facts.hasRequestCommand = true
        facts.hasContainers = true
        facts.filesSyncFromMac = true
        let text = AgentGuide.text(facts)
        #expect(text.contains("`aviary-browser`"))
        #expect(text.contains("pageId"))
        #expect(text.contains("list_pages"))
        #expect(text.contains("Never ask for a password in chat"))
        let lines = text.split(separator: "\n")
        #expect(lines.count <= 60)
        #expect(lines.allSatisfy { $0.count <= 120 })
    }
}
