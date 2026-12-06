import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

// Review F7a, note N5 (amendment C59): a base image build registers its own agent's network
// policy, so a Codex build reaches the Codex download hosts and never `downloads.claude.ai`,
// and a Claude Code build the reverse.

@Suite struct BaseBuildNetworkTests {
    static func claude() throws -> AgentDefinition {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("apps/Aviary/Resources/agents/claude-code.json")
        return try AgentDefinition.load(contentsOf: url)
    }

    /// The policy the base build of `agent` registers with the build gateways.
    private func registered(_ agent: AgentDefinition) async throws -> BuildNetworkPolicy? {
        let h = try await BaseHarness()
        defer { Task { await h.remove() } }
        let gateways = FakeBuildGateways()
        let driver = BuildDriver(
            folder: h.folder, database: h.database, host: h.checkingHost,
            freeBytes: h.free.function, clock: h.clock, wallClock: h.wall.function,
            notes: { h.notes.add($0) }, gateways: gateways)
        let builder = BaseImageBuilder(
            driver: driver, tool: h.tool, resources: h.resources, guest: h.guest)
        // The outcome does not matter here: the policy is registered before the VM boots.
        _ = try? await builder.build(h.request(agent: agent))
        return gateways.state.withLock { $0.registered }
    }

    @Test func aCodexBaseBuildHasTheCodexPolicy() async throws {
        let codex = try AgentDefinition.load(contentsOf: AgentDefinitionCodexTests.codexURL)
        let policy = try #require(try await registered(codex))
        #expect(policy == BuildNetworkPolicy.base(agentId: "codex"))
        #expect(policy.hosts.contains("github.com"))
        #expect(!policy.hosts.contains("downloads.claude.ai"))
    }

    @Test func aClaudeBaseBuildHasTheClaudePolicy() async throws {
        let policy = try #require(try await registered(try Self.claude()))
        #expect(policy == BuildNetworkPolicy.base(agentId: "claude-code"))
        #expect(policy.hosts.contains("downloads.claude.ai"))
        #expect(!policy.hosts.contains { $0.contains("github") })
    }
}
