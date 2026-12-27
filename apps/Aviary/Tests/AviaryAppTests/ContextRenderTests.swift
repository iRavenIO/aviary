import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Foundation
import SwiftUI
import Testing

/// Answers `mcpServers` with one fixed reply and takes every way change.
final class FixedMcpClient: McpServersClient, @unchecked Sendable {
    let reply: McpServersReply
    init(reply: McpServersReply) { self.reply = reply }
    func mcpServers(_ request: McpServersRequest) async throws -> McpServersReply { reply }
    func setMcpServerWay(_ request: SetMcpServerWayRequest) async throws {}
}

/// Renders the Context page in both colour schemes to `.build/render/`:
/// the lines on each way, one card per source with its servers and notes, and the empty page.
@MainActor @Suite struct ContextRenderTests {
    static let reply = McpServersReply(
        servers: [
            McpServerRow(
                name: "github", source: .claudeUser, transport: .http, way: .connect,
                hosts: ["api.githubcopilot.com"], hasSecret: true),
            McpServerRow(name: "git", source: .claudeUser, transport: .stdio, way: .copy),
            McpServerRow(name: "docs", source: .project, transport: .sse, way: .off),
        ],
        notes: [
            "The environment of the MCP server git is visible to the agent: GIT_DIR.",
            "The Codex configuration could not be read.",
        ], sources: McpSourceInfo.shipped)

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = ContextPageModel(client: FixedMcpClient(reply: Self.reply))
        await model.refresh()
        #expect(model.groups.count == 3)
        try ShellRenderTests.render(
            ContextPage(model: model, projects: ["/Users/x/web"]), name: "context-full",
            scheme: scheme, width: 1040, height: 1000)
        try D3PagesRenderTests.everyWidth(
            ContextPage(model: model, projects: ["/Users/x/web"]), "context", scheme, height: 1000)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = ContextPageModel(client: FixedMcpClient(reply: McpServersReply(servers: [])))
        await model.refresh()
        #expect(model.isEmpty)
        try ShellRenderTests.render(
            ContextPage(model: model), name: "context-empty", scheme: scheme, width: 1040,
            height: 800)
        try D3PagesRenderTests.drawStates(
            ContextPage(model: model), "context-empty", scheme)
        let fresh = ContextPageModel(client: nil)
        try D3PagesRenderTests.drawStates(
            ContextPage(model: fresh), "context-loading", scheme)
        await fresh.refresh()
        try D3PagesRenderTests.drawStates(ContextPage(model: fresh), "context-failed", scheme)
    }
}
