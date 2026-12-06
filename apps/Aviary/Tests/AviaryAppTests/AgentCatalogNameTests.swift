import AviaryAppCore
import AviaryDesignSystem
import Foundation
import Testing

/// Premium plan F6b: the pages take agent names from the bundled catalog, the empty Runs list
/// names each definition's command, and the colour of a definition is its design token.
@MainActor @Suite struct AgentCatalogNameTests {
    /// The definitions in the source tree, the folder the app bundles as `Resources/agents`.
    private static let agents = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/agents")

    @Test func codexIsNamedFromTheCatalog() {
        let catalog = SetupModel.builtInAgents(folder: Self.agents)
        #expect(RunsRowMapper.agentName("codex", catalog: catalog) == "Codex")
        #expect(RunsRowMapper.agentName("claude-code", catalog: catalog) == "Claude Code")
        #expect(RunsRowMapper.agentName("codex") == "Codex")
        #expect(DashboardPage.agentName("codex") == "Codex")
        #expect(DashboardPage.agentName("claude-code") == "Claude Code")
    }

    @Test func theCatalogNameWinsAndAnUnknownIdStaysAsItIs() {
        let catalog = [SetupAgent(id: "codex", title: "Codex CLI")]
        #expect(RunsRowMapper.agentName("codex", catalog: catalog) == "Codex CLI")
        #expect(RunsRowMapper.agentName("my-agent", catalog: catalog) == "my-agent")
    }

    @Test func theEmptyListNamesEachCommand() throws {
        #expect(RunsRowMapper.commands(definitionsIn: Self.agents) == ["claude", "codex"])
        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-f6b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(RunsRowMapper.commands(definitionsIn: empty) == ["claude"])
        #expect(RunsRowMapper.commands(definitionsIn: nil) == ["claude"])
    }

    @Test func activityKnowsCodexOnce() {
        #expect(ActivityRowView.agentNames.filter { $0 == "Codex" }.count == 1)
        #expect(ActivityRowView.agentNames.contains("Claude Code"))
    }

    @Test func eachDefinitionColourIsItsToken() throws {
        let tokens = ["claude-code": "agentClaudeCode", "codex": "agentCodex"]
        for (id, token) in tokens {
            let data = try Data(contentsOf: Self.agents.appendingPathComponent("\(id).json"))
            let top = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let colour = try #require(top["color"] as? String)
            let entry = try #require(Tokens.builtInAgentColors.first { $0.name == token })
            #expect(colour == entry.dark, "\(id)")
            #expect(colour == entry.light, "\(id)")
        }
    }
}
