import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Base images per agent in the app (premium plan E, task E2b).
@MainActor @Suite struct BaseImagesPerAgentTests {
    @Test func twoAgentsEachShowTheirBase() async {
        let client = FakeClient()
        client.images = [
            ImageSummary(kind: .base, agentId: "codex", version: 4, status: .building),
            ImageSummary(kind: .base, agentId: "claude-code", version: 2, status: .ready),
            ImageSummary(
                kind: .project, agentId: "codex", projectId: "p", version: 1, status: .ready),
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.baseImageAgents == ["claude-code", "codex"])
        #expect(model.baseImages["codex"]?.version == 4)
        #expect(model.baseImages["codex"]?.status == .building)
        #expect(model.baseImages["claude-code"]?.version == 2)
        // The line the app follows stays the claude-code one.
        #expect(model.baseImage?.agentId == "claude-code")
        await model.shutdown()
    }

    /// Negative: a base row with no agent is never shown under an empty name.
    @Test func aBaseWithNoAgentShowsUnderClaudeCode() async {
        let client = FakeClient()
        client.images = [
            ImageSummary(kind: .base, agentId: "", version: 3, status: .ready),
            ImageSummary(kind: .base, agentId: "claude-code", version: 1, status: .outdated),
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.baseImageAgents == ["claude-code"])
        #expect(model.baseImages["claude-code"]?.version == 3)
        #expect(model.baseImages["claude-code"]?.agentId == "claude-code")
        #expect(model.baseImages[""] == nil)
        await model.shutdown()
    }
}
