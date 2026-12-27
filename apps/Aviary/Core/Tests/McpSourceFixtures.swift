import AviaryKit

/// The two sources of this Mac as the daemon names them for the shipped agents.
extension McpServerSource {
    static let claudeUser = McpServerSource(rawValue: "claude-user")
    static let codexUser = McpServerSource(rawValue: "codex-user")
}

extension McpSourceInfo {
    static let shipped: [McpSourceInfo] = zip(McpSourceAllowed.files, ["Claude Code", "Codex"])
        .map { McpSourceInfo(file: $0, agentName: $1) }
}
