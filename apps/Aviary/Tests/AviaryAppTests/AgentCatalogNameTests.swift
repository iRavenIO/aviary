import AviaryAppCore
import AviaryDesignSystem
import Foundation
import Testing

/// The pages take agent names from the bundled catalog, the empty Runs list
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

    /// A step of a session with a title names the agent before it; one without a title names the
    /// agent once, with the project.
    @Test func activityNamesTheAgentOnce() {
        func place(_ agent: String, title: String?) -> String {
            let item = ActivityRenderTests.item(
                1, run: "run_01HZX3K5M7N9P2Q4R6S8T0V2W5", agent: agent, project: "notes-api-ef0eb5",
                title: title, kind: .net, summary: "GET", secondsAgo: 0)
            let row = ActivityModel.row(item, today: ActivityRenderTests.now, calendar: .current)
            return ActivityRowView(row: row).place
        }
        #expect(place("codex", title: "Tidy up") == "Codex \u{00B7} Tidy up")
        #expect(
            place("codex", title: nil) == RunTitle.title(agent: "Codex", project: "notes-api"))
        #expect(place("claude-code", title: "Tidy up") == "Claude Code \u{00B7} Tidy up")
    }

    /// A definition must hold a colour. The app does not draw it (an agent is known by its name), so
    /// it is one of the design's own: the word of a kind in the dark appearance.
    @Test func eachDefinitionColourIsOneOfTheDesign() throws {
        let tokens = ["claude-code": "kindVioletWord", "codex": "kindSeaWord"]
        for (id, token) in tokens {
            let data = try Data(contentsOf: Self.agents.appendingPathComponent("\(id).json"))
            let top = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let colour = try #require(top["color"] as? String)
            let entry = try #require(Tokens.kindColors.first { $0.name == token })
            #expect(colour == entry.dark, "\(id)")
        }
    }
}
