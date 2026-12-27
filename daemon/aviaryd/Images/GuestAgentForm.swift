import AviaryKit
import Foundation

/// What the guest must know of a run's agent: the part of its definition that goes into
/// `configureRun.agentForm` as JSON. `guest/linux/internal/agentform` reads it and refuses a key it
/// does not know, so a new key here needs a new guest protocol.
public struct GuestAgentForm: Encodable, Sendable, Equatable {
    public struct Hooks: Encodable, Sendable, Equatable {
        public var beforeTool: String?
        public var afterTool: String?
        public var tools = Tools()
        public var payload = Paths()
        public var neverAsks: String?
        public var commandRules: CommandRules?

        public init() {}
    }

    public struct Tools: Encodable, Sendable, Equatable {
        public var shell: String?
        public var subagent: String?
        public var read: String?
        public var servers: String?
    }

    public struct Paths: Encodable, Sendable, Equatable {
        public var event: String?
        public var tool: String?
        public var input: String?
        public var output: String?
        public var mode: String?
        public var cwd: String?
        public var session: String?
        public var subagentId: String?
        public var subagentType: String?
    }

    public struct CommandRules: Encodable, Sendable, Equatable {
        public var system: [String]?
        public var home: [String]?
        public var project: [String]?
        public var env: String?
        public var envPaths: [String]?
    }

    /// A file in the agent's home that the guest fills in or joins.
    public struct HomeFile: Encodable, Sendable, Equatable {
        public struct Key: Encodable, Sendable, Equatable {
            public var name: String
            public var levels: Int
            public var strict: Bool?
            public var keep: [String]?
        }

        public var path: String
        public var join: String
        public var keys: [Key]?
        public var block: String?
        public var seed: String?
        public var ifVariables: [String]?
        public var ifArgument: String?
    }

    public var home: [HomeFile]?
    public var hooks: Hooks?
    public var subagents: String?
    public var ownSubagents: String?

    public init(
        files: AgentDefinition.Files, hooks: AgentDefinition.Hooks?, home: [HomeFile] = []
    ) {
        self.home = home.isEmpty ? nil : home
        self.hooks = hooks?.guest
        self.subagents = files.subagents
        self.ownSubagents = files.ownSubagents
    }

    /// The JSON, with sorted keys. An agent with nothing to say gives `{}`: a guest that gets no
    /// form at all refuses the run, so hooks are never off without a word.
    /// `AgentDefinition.decode` refuses a definition with more than the guest takes.
    public func data() -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Only optional texts and lists: this cannot fail.
        return (try? encoder.encode(self)).map { Array($0) } ?? []
    }
}
