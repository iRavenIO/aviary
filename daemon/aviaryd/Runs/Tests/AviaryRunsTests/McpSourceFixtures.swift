import AviaryKit

@testable import AviaryRuns

/// The two sources of this Mac as the daemon names them for the shipped agents.
extension McpServerSource {
    static let claudeUser = McpServerSource(rawValue: "claude-user")
    static let codexUser = McpServerSource(rawValue: "codex-user")
}

/// The reader with the two shipped sources at paths the test chooses.
extension HostMcpReader {
    static let maxClaudeUserFileBytes = McpSourceAllowed.files[0].maxBytes ?? 0

    static func read(
        claudeUserFile: String? = nil, codexFile: String? = nil, projectRoot: String? = nil
    ) -> HostMcpRead {
        let sources = zip(
            McpSourceAllowed.files, [(claudeUserFile, "Claude Code"), (codexFile, "Codex")]
        ).compactMap { file, given -> Source? in
            given.0.map {
                Source(
                    file: file, path: $0,
                    subject: McpSourceInfo(file: file, agentName: given.1).subject)
            }
        }
        return read(sources, projectRoot: projectRoot)
    }
}
