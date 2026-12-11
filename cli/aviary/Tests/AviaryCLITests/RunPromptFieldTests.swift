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

    /// D3: `auto` is no longer a model; the flag is refused before the daemon and nothing is sent.
    @Test func modelAutoIsRefusedForEveryAgent() async throws {
        for agent in ["codex", "claude-code"] {
            let world = try RunWorld()
            world.agentsFolder = Self.shipped
            #expect(try await world.run(["run", "--agent", agent, "--model", "auto"]) == 64)
            #expect(
                world.stderr.contains(
                    "auto is no longer a model; leave the flag out to use the agent's default"))
            #expect(world.daemon.state.withLock { $0.requests.isEmpty })
        }
    }

    @Test func aPlainModelIsSent() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--no-banner", "--model", "opus"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.model == "opus")
    }
}
