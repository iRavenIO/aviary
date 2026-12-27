import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// While a policy forces or limits how the agent runs, the agent's arguments and
/// its variables from the person's levels are refused in the fold, each as a `RefusedValue`,
/// unless the policy lists the arguments under `allow: run.agent.args`.
@Suite struct PolicyAgentChannelTests {
    typealias T = PrecedenceFoldTests
    typealias P = PolicyFoldTests

    /// Switches of Claude Code and Codex that change permissions or the model.
    static let steering = [
        "--permission-mode", "bypassPermissions", "--settings", "x", "-a", "never",
        "--full-auto", "-c", "approval_policy=never", "-m", "x",
    ]

    static func levels(_ args: [String]) throws -> [LevelInput] {
        let list = "[" + args.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
        return [
            try T.level(.agent, #"{"run": {"agent": {"args": ["--verbose"]}}}"#),
            try T.level(
                .project,
                #"{"run": {"agent": {"args": "# + list
                    + #"}, "env": {"ANTHROPIC_MODEL": "x", "OPENAI_BASE_URL": "y", "FOO": "1"}}}"#
            ),
        ]
    }

    static func args(_ result: FoldResult) -> [String]? {
        result.tree.node(at: T.path("run.agent.args"))?.sequence?.compactMap(\.string)
    }

    /// Security negative test: each steering switch and each agent variable is refused under a
    /// policy that limits the model, and listed naming the policy.
    @Test func aPolicyOnTheModelRefusesTheArgumentsAndAgentVariables() throws {
        let policy = try P.policy(allow: #"{"run.agent.model": ["sonnet"]}"#)
        let result = PrecedenceFold.fold(try Self.levels(Self.steering), policy: policy)
        #expect(Self.args(result) == [])
        #expect(T.string(result, "run.env.ANTHROPIC_MODEL") == nil)
        #expect(T.string(result, "run.env.OPENAI_BASE_URL") == nil)
        #expect(T.string(result, "run.env.FOO") == "1")
        let refused = result.refused.filter(\.byPolicy)
        // Every project argument, the agent level's one, and the two variables.
        #expect(refused.count == Self.steering.count + 1 + 2)
        #expect(refused.allSatisfy { $0.reason.contains("acme") })
        #expect(!P.refused(result, "run.env.ANTHROPIC_MODEL").isEmpty)
    }

    /// Each force or allow of the agent keys governs: skipPermissions, hookSet, effort, signIn.
    @Test func eachGovernedKeyRefusesTheArguments() throws {
        let policies = [
            try P.policy(force: #"{"run": {"agent": {"skipPermissions": false}}}"#),
            try P.policy(force: #"{"run": {"agent": {"hookSet": "none"}}}"#),
            try P.policy(allow: #"{"run.agent.effort": ["low"]}"#),
            try P.policy(allow: #"{"run.agent.signIn": ["api-key"]}"#),
        ]
        for policy in policies {
            let result = PrecedenceFold.fold(try Self.levels(["--full-auto"]), policy: policy)
            #expect(Self.args(result) == [])
            #expect(T.string(result, "run.env.ANTHROPIC_MODEL") == nil)
        }
    }

    /// Negative control: no policy, or a policy that governs nothing of the agent, keeps all.
    @Test func withoutAGoverningPolicyEverythingPasses() throws {
        for policy in [nil, try P.policy(allow: #"{"run.profile": ["strict", "standard"]}"#)] {
            let result = PrecedenceFold.fold(try Self.levels(Self.steering), policy: policy)
            #expect(Self.args(result) == Self.steering)
            #expect(T.string(result, "run.env.ANTHROPIC_MODEL") == "x")
            #expect(result.refused.isEmpty)
        }
    }

    /// `allow: run.agent.args` lets the listed arguments through, and only those.
    @Test func listedArgumentsPass() throws {
        let policy = try P.policy(
            allow: #"{"run.agent.model": ["sonnet"], "run.agent.args": ["--verbose", "-p"]}"#)
        let result = PrecedenceFold.fold(
            try Self.levels(["--verbose", "-m", "x", "-p"]), policy: policy)
        #expect(Self.args(result) == ["--verbose", "-p"])
        #expect(P.refused(result, "run.agent.args[1]").count == 1)
        #expect(P.refused(result, "run.agent.args[2]").count == 1)
        // The run flag arguments, which are no level, follow the same list.
        #expect(policy.refusedRunArguments(["--verbose", "--full-auto"]) == ["--full-auto"])
        let bare = try P.policy(allow: #"{"run.agent.model": ["sonnet"]}"#)
        #expect(bare.refusedRunArguments(["--verbose"]) == ["--verbose"])
        #expect(try P.policy().refusedRunArguments(["--full-auto"]) == [])
    }
}
