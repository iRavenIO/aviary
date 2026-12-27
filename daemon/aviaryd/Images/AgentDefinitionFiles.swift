import AviaryKit
import Foundation

// The `files` and `hooks` blocks of an agent definition. A path is
// written as `guidePath` is: absolute for a file only root can change, `~/` for one in the agent's
// home folder.

extension AgentDefinition {
    /// Where the files go that Aviary writes for a run. A part that is missing is a file the agent
    /// has no place for.
    public struct Files: Sendable, Equatable {
        /// The read-only copy of the shared memory.
        public struct Notebook: Sendable, Equatable {
            /// The file. When it is also the guide's path, the copy follows the guide in it.
            public let path: String
            /// The memory file that names the copy, after the guide when the guide is there too.
            public let importIn: String?
            /// The line that names it; `{path}` stands for `path`.
            public let importLine: String?

            public init(path: String, importIn: String? = nil, importLine: String? = nil) {
                self.path = path
                self.importIn = importIn
                self.importLine = importLine
            }

            /// The import line with the path in it and its line end; empty when there is none.
            public var importText: String {
                importLine.map { $0.replacingOccurrences(of: "{path}", with: path) + "\n" } ?? ""
            }
        }

        /// The agent's own file of MCP servers.
        public struct Servers: Sendable, Equatable {
            public enum Format: String, Sendable, Equatable {
                case json, toml
            }

            /// Below the home folder, with no `~/`.
            public let homePath: String
            public let format: Format
            /// The key of the object, or the name of the table, that holds the servers by name.
            public let table: String

            public init(homePath: String, format: Format, table: String) {
                self.homePath = homePath
                self.format = format
                self.table = table
            }
        }

        public let notebook: Notebook?
        /// The path of a subagent's definition; `{name}` stands for its name.
        public let subagents: String?
        /// The path of a skill; `{name}` stands for its name.
        public let skill: String?
        public let servers: Servers?
        /// The folder of a person's own subagents, below the home and below a project.
        public let ownSubagents: String?

        public static let none = Files()

        public init(
            notebook: Notebook? = nil, subagents: String? = nil, skill: String? = nil,
            servers: Servers? = nil, ownSubagents: String? = nil
        ) {
            self.ownSubagents = ownSubagents
            self.notebook = notebook
            self.subagents = subagents
            self.skill = skill
            self.servers = servers
        }
    }

    /// How the agent takes hooks: its names for Aviary's moments and for the tools a hook asks for.
    /// They go into the managed settings file, or into `file` when the agent has one for hooks.
    public struct Hooks: Sendable, Equatable {
        public let file: String?
        public let beforeTool: String?
        public let afterTool: String?
        public let turnEnd: String?
        public let prompt: String?
        public let shellTool: String?
        public let subagentTool: String?
        /// Whether a hook runs for the tool calls of a subagent. Nil: not known.
        public let coversSubagents: Bool?
        /// What only the hook program in the guest reads: its tools, the paths of its input and the
        /// agent's own command rules (`GuestAgentForm`).
        public let guest: GuestAgentForm.Hooks

        public init(
            file: String? = nil, beforeTool: String? = nil, afterTool: String? = nil,
            turnEnd: String? = nil, prompt: String? = nil, shellTool: String? = nil,
            subagentTool: String? = nil, coversSubagents: Bool? = nil,
            guest: GuestAgentForm.Hooks = GuestAgentForm.Hooks()
        ) {
            self.guest = guest
            self.file = file
            self.beforeTool = beforeTool
            self.afterTool = afterTool
            self.turnEnd = turnEnd
            self.prompt = prompt
            self.shellTool = shellTool
            self.subagentTool = subagentTool
            self.coversSubagents = coversSubagents
        }
    }

    /// Checks what the schema cannot say of `files`.
    /// Only a file of the fixed list: a definition must not make the daemon read any other file.
    /// The refusal never quotes the text.
    static func mcpSource(_ block: ConfigAgentDefinition.Mcp.OnMac) throws -> McpSourceFile {
        guard let path = block.path, let key = block.key,
            let file = McpSourceAllowed.file(path: path, key: key)
        else {
            throw invalid("\"mcp.onMac\" is not one of the files Aviary reads, with its key")
        }
        return file
    }

    static func filesBlock(_ block: ConfigAgentDefinition.Files) throws -> Files {
        func path(_ text: String?, _ key: String, system: Bool = false) throws -> String? {
            guard let text else { return nil }
            guard isValidGuidePath(text), !system || text.hasPrefix("/") else {
                throw invalid(
                    "\"files.\(key)\" must be " + (system ? "" : "\"~/\" and a path or ")
                        + "an absolute path, with no \"..\" part")
            }
            return text
        }
        func named(_ text: String?, _ key: String) throws -> String? {
            guard let text = try path(text, key, system: true) else { return nil }
            guard text.components(separatedBy: "{name}").count == 2 else {
                throw invalid("\"files.\(key)\" must hold \"{name}\" exactly once")
            }
            return text
        }
        var notebook: Files.Notebook?
        if let given = block.notebook, let place = try path(given.path, "notebook.path") {
            let importIn = try path(given.importIn, "notebook.importIn", system: true)
            // The import names a file only root can change; a file at home is read as it is.
            guard (importIn != nil) == place.hasPrefix("/"),
                (importIn == nil) == (given.importLine == nil),
                given.importLine?.contains("{path}") ?? true
            else {
                throw invalid(
                    "\"files.notebook\" needs \"importIn\" and \"importLine\" with \"{path}\" for "
                        + "an absolute path, and neither for one below \"~/\"")
            }
            notebook = Files.Notebook(
                path: place, importIn: importIn, importLine: given.importLine)
        }
        var servers: Files.Servers?
        if let given = block.servers, let place = try path(given.path, "servers.path") {
            guard place.hasPrefix("~/"), let table = given.table, let format = given.format else {
                throw invalid("\"files.servers.path\" must be \"~/\" and a path")
            }
            servers = Files.Servers(
                homePath: String(place.dropFirst(2)), format: format == .json ? .json : .toml,
                table: table)
        }
        return Files(
            notebook: notebook, subagents: try named(block.subagents, "subagents"),
            skill: try named(block.skill, "skill"), servers: servers,
            ownSubagents: block.ownSubagents)
    }

    static func hooksBlock(_ block: ConfigAgentDefinition.Hooks) throws -> Hooks {
        if let file = block.file, !file.hasPrefix("/") || !isValidGuidePath(file) {
            throw invalid("\"hooks.file\" must be an absolute path with no \"..\" part")
        }
        return Hooks(
            file: block.file, beforeTool: block.moments?.beforeTool,
            afterTool: block.moments?.afterTool, turnEnd: block.moments?.turnEnd,
            prompt: block.moments?.prompt, shellTool: block.tools?.shell,
            subagentTool: block.tools?.subagent, coversSubagents: block.coversSubagents,
            guest: try guestHooks(block))
    }

    private static func guestHooks(
        _ block: ConfigAgentDefinition.Hooks
    ) throws -> GuestAgentForm.Hooks {
        var out = GuestAgentForm.Hooks()
        out.beforeTool = block.moments?.beforeTool
        out.afterTool = block.moments?.afterTool
        out.neverAsks = block.neverAsks
        out.tools = GuestAgentForm.Tools(
            shell: block.tools?.shell, subagent: block.tools?.subagent, read: block.tools?.read,
            servers: block.tools?.servers)
        let payload = block.payload
        out.payload = GuestAgentForm.Paths(
            event: payload?.event, tool: payload?.tool, input: payload?.input,
            output: payload?.output, mode: payload?.mode, cwd: payload?.cwd,
            session: payload?.session, subagentId: payload?.subagentId,
            subagentType: payload?.subagentType)
        if let rules = block.commandRules {
            // Without a place nothing tells a hook that the person has rules.
            guard
                !(rules.system ?? []).isEmpty || !(rules.home ?? []).isEmpty
                    || !(rules.project ?? []).isEmpty
            else {
                throw invalid(
                    "\"hooks.commandRules\" needs a place in \"system\", \"home\" or "
                        + "\"project\"")
            }
            guard (rules.env == nil) == (rules.envPaths ?? []).isEmpty else {
                throw invalid("\"hooks.commandRules\" needs \"env\" and \"envPaths\" together")
            }
            out.commandRules = GuestAgentForm.CommandRules(
                system: rules.system, home: rules.home, project: rules.project, env: rules.env,
                envPaths: rules.envPaths)
        }
        return out
    }

    static let maxHomeFiles = 8
    static let maxHomeKeys = 8

    /// Checks what the schema cannot say of `home`: the guest refuses the whole form for a fault.
    static func homeBlock(
        _ block: [ConfigAgentDefinition.HomeItem]
    ) throws -> [GuestAgentForm.HomeFile] {
        // The guest refuses the whole form past these (`home.go`, homeFiles and homeKeys).
        guard block.count <= maxHomeFiles else {
            throw invalid("\"home\" must hold at most \(maxHomeFiles) files")
        }
        var paths: Set<String> = []
        return try block.enumerated().map { index, item in
            let place = "home[\(index)]"
            guard let path = item.path, let join = item.join, paths.insert(path).inserted else {
                throw invalid("\"\(place).path\" repeats a path")
            }
            guard (item.keys?.count ?? 0) <= maxHomeKeys else {
                throw invalid("\"\(place).keys\" must hold at most \(maxHomeKeys) keys")
            }
            guard (join == .block) == (item.block != nil),
                join == .json || item.keys == nil, join != .block || item.seed == nil
            else {
                throw invalid(
                    "\"\(place)\" needs \"block\" for a block only, \"keys\" for json only, and "
                        + "no \"seed\" for a block")
            }
            if let seed = item.seed,
                !((try? JSONSerialization.jsonObject(with: Data(seed.utf8))) is [String: Any])
            {
                throw invalid("\"\(place).seed\" is not a JSON object")
            }
            return GuestAgentForm.HomeFile(
                path: path, join: join.rawValue,
                keys: item.keys?.map {
                    GuestAgentForm.HomeFile.Key(
                        name: $0.name ?? "", levels: $0.levels ?? 1, strict: $0.strict,
                        keep: $0.keep)
                }, block: item.block, seed: item.seed, ifVariables: item.ifVariables,
                ifArgument: item.ifArgument)
        }
    }
}
