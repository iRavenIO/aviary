import AviaryKit
import Foundation
import Testing

@testable import aviary

/// Amendment C69: the prompt travels as the request's own field, and `--model auto` needs an
/// agent whose definition lists models.
@Suite struct RunPromptFieldTests {
    static let shipped = ShimInstallerTests.bundledAgentsFolder

    @Test func thePromptIsTheRequestsOwnFieldAndNoAgentArgument() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--no-banner", "--prompt", "fix", "the", "bug"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.prompt?.text == "fix the bug")
        #expect(request.arguments.isEmpty)
    }

    @Test func noPromptSendsNoPromptField() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--no-banner", "--", "one"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.prompt == nil && request.arguments == ["one"])
    }

    /// Security negative test: the prompt rules still hold for the field; a prompt that starts
    /// with a dash is refused and nothing is sent.
    @Test func aPromptThatStartsWithADashIsStillRefused() async throws {
        let world = try RunWorld()
        #expect(try await world.run(["run", "--prompt", "-rf", "x"]) == 64)
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func modelAutoIsSentForAnAgentWithModels() async throws {
        let world = try RunWorld()
        world.agentsFolder = Self.shipped
        _ = try await world.run(["run", "--no-banner", "--model", "auto"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.model == "auto" && request.asksForAutoModel)
    }

    /// Security negative test: Codex lists no models, so Auto has nothing to choose from.
    @Test func modelAutoIsRefusedForAnAgentWithNoModels() async throws {
        let world = try RunWorld()
        world.agentsFolder = Self.shipped
        #expect(try await world.run(["run", "--agent", "codex", "--model", "auto"]) == 64)
        #expect(world.stderr.contains("--model auto is not available for codex"))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func theRefusalNeedsAKnownEmptyList() throws {
        let run = try #require(
            try AviaryCommand.parseAsRoot(["run", "--agent", "codex", "--model", "auto"])
                as? RunCommand)
        #expect(run.refusal(known: ["codex"], agentModels: nil) == nil)
        #expect(run.refusal(known: ["codex"], agentModels: ["a"]) == nil)
        #expect(run.refusal(known: ["codex"], agentModels: [])?.contains("lists no models") == true)
        #expect(RunAgentModels.models(of: "codex", folder: Self.shipped) == [])
        #expect(RunAgentModels.models(of: "claude-code", folder: Self.shipped)?.isEmpty == false)
        #expect(RunAgentModels.models(of: "../codex", folder: Self.shipped) == nil)
    }
}
