import AviaryConfig
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Testing

@testable import aviaryd

// The models and effort levels a run offers are the definition's lists
// narrowed by the run's policy `allow`; a live change outside it is refused.

@Suite struct PolicyModelListTests {
    private static let options = AgentModelOptions(
        modelArgs: ["--model", "{model}"], models: ["opus", "sonnet", "haiku"],
        effortArgs: ["--effort", "{effort}"], effortLevels: ["low", "medium", "high"])

    private func offered(policy: String?) async throws -> (RunPolicyReply, AviaryError?) {
        let runs = FakeRuns(order: Shared([]))
        let id = FakeRuns.newID()
        runs.active.withLock { $0 = [id] }
        let stored = FakeReader.run(id, state: .running)
        let fixture = try ServeFixture(runs: runs, stored: [stored])
        defer { fixture.remove() }
        let root = ConfigRoot(path: fixture.box.sandbox.root)
        if let policy {
            try policy.write(
                toFile: fixture.box.sandbox.root + "/" + ConfigRoot.policyFileName,
                atomically: true, encoding: .utf8)
        }
        let allow = LiveAllowRules(
            store: fixture.services.config, root: root, gateways: NoRunGateway(),
            agentOptions: { _ in Self.options })
        let reply = try await allow.policy(run: stored)
        var refusal: AviaryError?
        do {
            _ = try await allow.setProjectSetting(
                SetProjectSettingRequest(
                    runId: id.rawValue, key: "run.agent.model", value: "haiku"),
                run: stored)
        } catch { refusal = error as? AviaryError }
        return (reply, refusal)
    }

    @Test func listsAreNarrowedByAllow() async throws {
        let text = """
            schema: 1
            kind: Policy
            id: acme
            version: 7
            allow:
              run.agent.model: [opus, sonnet]
              run.agent.effort: [low]
            """
        let (reply, refusal) = try await offered(policy: text)
        #expect(reply.agentModels == ["opus", "sonnet"])
        #expect(reply.agentEffortLevels == ["low"])
        #expect(refusal?.code == .invalidState && refusal?.message.contains("acme") == true)
    }

    @Test func noPolicyOffersTheDefinitionsLists() async throws {
        let (reply, refusal) = try await offered(policy: nil)
        #expect(reply.agentModels == Self.options.models)
        #expect(reply.agentEffortLevels == Self.options.effortLevels)
        #expect(refusal?.code != .invalidState)
    }
}
