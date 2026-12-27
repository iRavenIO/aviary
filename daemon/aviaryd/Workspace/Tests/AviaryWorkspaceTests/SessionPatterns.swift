import AviaryKit

extension AgentSessionPattern {
    /// The `sessions` of the two shipped definitions; `AgentDefinitionTests` holds them to these.
    static let claudeProjects = AgentSessionPattern(
        root: ".claude/projects", pattern: "{folder}/{session}.jsonl")!
    static let codexRollouts = AgentSessionPattern(
        root: ".codex/sessions",
        pattern: "{digits:4}/{digits:2}/{digits:2}/rollout-{stamp}-{session}.jsonl")!
}
