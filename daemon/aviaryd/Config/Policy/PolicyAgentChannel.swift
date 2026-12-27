import AviaryKit
import Foundation

/// While a policy forces or limits how the agent runs, the agent's arguments and
/// its own environment variables from the levels below the policy cannot steer it around the
/// policy. A deny list of known switches cannot keep up with the agents; refusing the whole
/// channel can. The fold applies these rules like any `allow` rule, so each refused value is
/// listed as a `RefusedValue`.
extension PolicyDocument {
    /// The keys whose force or `allow` makes the policy govern the agent.
    public static let governedAgentPaths: [KeyPath] = [
        modelPath, effortPath, KeyPath(keys: "run", "agent", "skipPermissions"),
        KeyPath(keys: "run", "agent", "hookSet"), signInPath,
    ]

    /// `run.agent.args`.
    public static let agentArgsPath = KeyPath(keys: "run", "agent", "args")

    /// The prefixes of the variables the agents read their model, permissions or sign-in from.
    public static let agentEnvironmentPrefixes = ["ANTHROPIC_", "CLAUDE_", "CODEX_", "OPENAI_"]

    /// True when the policy forces or limits one of `governedAgentPaths`.
    public var governsAgent: Bool {
        Self.governedAgentPaths.contains { path in
            force.node(at: path) != nil || allowRule(for: path) != nil
        }
    }

    /// The words of a refusal.
    var channelReason: String {
        "it governs the agent's model, effort, permissions, hooks or sign-in, so the agent's "
            + "arguments and variables cannot be set below it unless it lists them under allow"
    }

    /// The policy's rule for `path`, nil when it sets none: the written
    /// `allow: run.agent.args` (patterns), else no argument at all; and no `run.env` variable
    /// with one of `agentEnvironmentPrefixes`. Nil when the policy does not govern the agent.
    public func channelRule(for path: KeyPath) -> PolicyAllowRule? {
        guard governsAgent else { return nil }
        let mark = SourceMark(file: "", line: 0, column: 0)
        if path == Self.agentArgsPath {
            return allowRule(for: path)
                ?? PolicyAllowRule(
                    key: "run.agent.args", keys: ["run", "agent", "args"], form: .patterns([]),
                    mark: mark, reason: channelReason)
        }
        let steps = path.components.compactMap { component -> String? in
            if case .key(let key) = component { return key }
            return nil
        }
        guard steps.count == 3, path.components.count == 3, steps[0] == "run", steps[1] == "env",
            Self.agentEnvironmentPrefixes.contains(where: { steps[2].hasPrefix($0) })
        else { return nil }
        return PolicyAllowRule(
            key: path.description, keys: steps, form: .values([]), mark: mark,
            reason: channelReason)
    }

    /// The run flag arguments (not a configuration level, so the fold never sees them) that
    /// the policy refuses: every one the written `allow: run.agent.args` does not match.
    /// Empty when the policy does not govern the agent.
    public func refusedRunArguments(_ arguments: [String]) -> [String] {
        guard let rule = channelRule(for: Self.agentArgsPath) else { return [] }
        let mark = SourceMark(file: "", line: 0, column: 0)
        return arguments.filter { !rule.allowsEntry(ConfigNode(.string($0), mark: mark)) }
    }
}
