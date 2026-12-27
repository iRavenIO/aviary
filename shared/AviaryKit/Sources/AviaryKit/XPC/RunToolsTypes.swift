import Foundation

// The tools given to a run's agent. One call, `runTools`: with
// `disabledMcp` nil it reads the run's choice, with a list it saves it. The choice is read
// when the agent starts again (a resume of the run), never while it runs.

public enum RunToolsLimits {
    /// The most MCP server names of one choice. The bound of the servers a
    /// project may name.
    public static let maxNames = McpLimits.maxRows

    static let notValid = AviaryError(.invalidState, message: "The tool choice is not valid.")
}

/// `runTools(RunToolsRequest) -> RunToolsReply`.
public struct RunToolsRequest: Codable, Sendable, Equatable {
    public var runId: String
    /// Nil reads the choice. A list (also an empty one) saves it as the run's choice.
    public var disabledMcp: [String]?

    public init(runId: String, disabledMcp: [String]? = nil) {
        self.runId = runId
        self.disabledMcp = disabledMcp
    }

    /// The names must be MCP server names, each once, within the bound.
    public func validate() throws(AviaryError) {
        guard RunID(rawValue: runId) != nil else { throw RunToolsLimits.notValid }
        guard let names = disabledMcp else { return }
        guard names.count <= RunToolsLimits.maxNames,
            names.allSatisfy(ProjectSettingLimits.isMcpServerName),
            Set(names).count == names.count
        else { throw RunToolsLimits.notValid }
    }
}

/// The reply of `runTools`: the run's choice after the call.
public struct RunToolsReply: Codable, Sendable, Equatable {
    /// The MCP servers the person switched off for this run, sorted.
    public var disabledMcp: [String]

    public init(disabledMcp: [String] = []) {
        self.disabledMcp = disabledMcp
    }
}
