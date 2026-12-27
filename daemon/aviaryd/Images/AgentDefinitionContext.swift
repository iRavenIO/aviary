import AviaryKit
import Foundation

// The `context` block of an agent definition. Everything agent-specific about the context window comes from here.

/// One entry of `context.files`: a file or folder of the
/// guest that Aviary may list or read for the owner, named by `id`. The path is relative to
/// the agent's home folder or to the workspace.
public struct AgentContextFile: Sendable, Equatable {
    /// `home` or `workspace`.
    public enum Base: String, Sendable, Equatable {
        case home
        case workspace
    }

    public let id: String
    public let title: String
    public let base: Base
    /// Clean and relative: no empty part, `.`, `..`, NUL, leading or trailing `/`.
    public let path: String
    /// True for a folder (its regular files are listed), false for one file.
    public let folder: Bool

    public static let maxPathBytes = 512
    public static let maxTitleCharacters = 64

    public init(id: String, title: String, base: Base, path: String, folder: Bool = false) {
        self.id = id
        self.title = title
        self.base = base
        self.path = path
        self.folder = folder
    }

    /// True when `id` is 1 to 32 characters of `a` to `z`, `0` to `9` and `-`.
    public static func isValidId(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        return (1...32).contains(bytes.count)
            && bytes.allSatisfy {
                (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D
            }
    }

    /// True when `path` is a clean relative path of at most `maxPathBytes` bytes.
    public static func isCleanRelative(_ path: String) -> Bool {
        guard path.utf8.count <= maxPathBytes, !path.isEmpty, !path.utf8.contains(0) else {
            return false
        }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }
}

extension AgentDefinition {
    /// The `context` block, read and checked when the definition is read.
    public struct Context: Sendable, Equatable {
        /// `context.sift`: `post` replaces the output after the command,
        /// `wrap` starts the command through `aviary-sift run`.
        public enum SiftAttach: String, Sendable, Equatable {
            case post, wrap
        }

        /// One entry of `windows`: the window of the models whose name matches `model`.
        public struct Window: Sendable, Equatable {
            /// A model name pattern; `*` stands for any run of characters.
            public let model: String
            /// The model's context window, in tokens.
            public let tokens: Int
            /// The tokens at which the agent compacts by itself when the size is `auto`. Nil when
            /// the definition does not say.
            public let autoCompact: Int?

            public init(model: String, tokens: Int, autoCompact: Int? = nil) {
                self.model = model
                self.tokens = tokens
                self.autoCompact = autoCompact
            }

            /// True when `name` matches `model`.
            public func matches(_ name: String) -> Bool {
                Context.glob(Array(model), Array(name))
            }
        }

        /// The reader of token use, such as `anthropic-messages`. Nil when not named.
        public let usage: String?
        /// The windows per model pattern, in the order written.
        public let windows: [Window]
        /// The arguments that name the run's MCP server file to the agent. `{file}` is one whole entry or the value of `--name={file}` and stands for the
        /// file's path in the guest. Nil: the agent has no MCP server switch.
        public let mcpArgs: [String]?
        /// Accepted and stored for a later stage; not used yet.
        public let hookSets: [String]
        /// Accepted and stored for a later stage; not used yet.
        public let managedSettings: String?
        /// How Sift is attached to the agent. Nil: the agent does not offer it.
        public let sift: SiftAttach?
        /// The files and folders of the guest that may be listed and read, at most `maxEntries`.
        public let files: [AgentContextFile]

        /// The element of `mcpArgs` that the MCP server file's path replaces.
        public static let filePlaceholder = "{file}"
        /// The most bytes in one argument of `mcpArgs`.
        public static let maxArgumentBytes = 64
        /// The most entries of `mcpArgs`, `windows` or `hookSets`.
        public static let maxEntries = 16
        /// The largest window or size a definition may name, in tokens.
        public static let maxTokens = 100_000_000

        public init(
            usage: String? = nil, windows: [Window] = [], mcpArgs: [String]? = nil,
            hookSets: [String] = [],
            managedSettings: String? = nil, files: [AgentContextFile] = [],
            sift: SiftAttach? = nil
        ) {
            self.usage = usage
            self.windows = windows
            self.mcpArgs = mcpArgs
            self.hookSets = hookSets
            self.managedSettings = managedSettings
            self.files = files
            self.sift = sift
        }

        /// The window entry for `model`: of the entries that match, the one with the most
        /// characters that are not `*`; the first written wins a tie. Nil when the model is not
        /// known or none matches.
        public func window(forModel model: String?) -> Window? {
            guard let model, AgentModelValue.isValid(model) else { return nil }
            var best: Window?
            var bestWeight = -1
            for window in windows where window.matches(model) {
                let weight = window.model.filter { $0 != "*" }.count
                if weight > bestWeight {
                    best = window
                    bestWeight = weight
                }
            }
            return best
        }

        /// `mcpArgs` with `file` in place of `{file}`, or nil when the agent has no `mcpArgs` or
        /// the list or `file` is not safe to pass. `file` must be an absolute guest path of safe
        /// characters (`isSafeArgument`), so it can never be read as an option.
        public func mcpArguments(file: String) -> [String]? {
            guard let mcpArgs, file.hasPrefix("/"), Self.isSafeArgument(file),
                !file.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
            else { return nil }
            // Checked again here, so a value built without the parser is never passed.
            guard Self.areOptionArguments(mcpArgs, placeholder: Self.filePlaceholder) else {
                return nil
            }
            return mcpArgs.map {
                $0.contains(Self.filePlaceholder)
                    ? $0.replacingOccurrences(of: Self.filePlaceholder, with: file) : $0
            }
        }

        /// The option names of `mcpArgs` that the person's own arguments may not hold while a
        /// run has an MCP allowlist: every entry that starts with `-`, and the
        /// name part of `--name={file}`. Empty when the agent has no `mcpArgs`.
        public var mcpSwitches: [String] {
            Self.switches(of: mcpArgs)
        }

        /// True when one of `arguments` is a switch of `names`, in either form `--switch` or
        /// `--switch=value`.
        public static func holdsSwitch(_ arguments: [String], of names: [String]) -> Bool {
            arguments.contains { argument in
                names.contains { argument == $0 || argument.hasPrefix($0 + "=") }
            }
        }

        private static func switches(of list: [String]?) -> [String] {
            (list ?? []).compactMap { entry in
                guard entry.hasPrefix("-") else { return nil }
                if let equals = entry.firstIndex(of: "=") { return String(entry[..<equals]) }
                return entry
            }
        }

        /// True when `text` is an option name: `--`, a lower-case ASCII letter, then lower-case
        /// letters, digits or `-` (`^--[a-z][a-z0-9-]{0,62}$`), and at most `maxArgumentBytes`. So no `--` alone, no
        /// value (`--settings=/x`), no bare word and no short option (`-x`).
        public static func isOptionName(_ text: String) -> Bool {
            let bytes = Array(text.utf8)
            guard (3...maxArgumentBytes).contains(bytes.count), bytes[0] == UInt8(ascii: "-"),
                bytes[1] == UInt8(ascii: "-"),
                (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(bytes[2])
            else { return false }
            return bytes.dropFirst(3).allSatisfy { byte in
                (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-")
            }
        }

        /// True when `list` is 1 to `maxEntries` entries, exactly one of which holds
        /// `placeholder`, either as the whole entry or as `--name=<placeholder>`, and every other
        /// entry is an option name (`isOptionName`). Used for `mcpArgs` (`{file}`), at load and again at launch.
        public static func areOptionArguments(_ list: [String], placeholder: String) -> Bool {
            guard (1...maxEntries).contains(list.count),
                list.allSatisfy({ $0.utf8.count <= maxArgumentBytes })
            else { return false }
            let holding = list.filter { $0.contains(placeholder) }
            guard holding.count == 1, let entry = holding.first else { return false }
            let suffix = "=" + placeholder
            let entryValid =
                entry == placeholder
                || (entry.hasSuffix(suffix) && isOptionName(String(entry.dropLast(suffix.count))))
            return entryValid
                && list.allSatisfy { $0 == entry || isOptionName($0) }
        }

        /// True when `text` is a safe literal argument: 1 to `maxArgumentBytes` ASCII letters,
        /// digits, `-`, `_`, `.`, `=`, `/`, `:`, `,`, `+` or `@`. So no shell metacharacter,
        /// space, quote, brace, line break, NUL or character outside ASCII.
        public static func isSafeArgument(_ text: String) -> Bool {
            let bytes = Array(text.utf8)
            guard (1...maxArgumentBytes).contains(bytes.count) else { return false }
            return bytes.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"):
                    return true
                case UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "="),
                    UInt8(ascii: "/"), UInt8(ascii: ":"), UInt8(ascii: ","), UInt8(ascii: "+"),
                    UInt8(ascii: "@"):
                    return true
                default:
                    return false
                }
            }
        }

        /// A `*` glob over characters, without backtracking blow-up: patterns and names are at
        /// most 64 bytes.
        static func glob(_ pattern: [Character], _ name: [Character]) -> Bool {
            var p = 0
            var n = 0
            var star = -1
            var mark = 0
            while n < name.count {
                if p < pattern.count, pattern[p] != "*", pattern[p] == name[n] {
                    p += 1
                    n += 1
                } else if p < pattern.count, pattern[p] == "*" {
                    star = p
                    mark = n
                    p += 1
                } else if star >= 0 {
                    p = star + 1
                    mark += 1
                    n = mark
                } else {
                    return false
                }
            }
            while p < pattern.count, pattern[p] == "*" { p += 1 }
            return p == pattern.count
        }
    }

    /// Checks what the schema cannot say of the `context` block. Every refusal names the key,
    /// never quotes the text.
    static func contextBlock(
        _ block: ConfigAgentDefinition.Context, agent: String
    ) throws -> Context {
        // `{file}` is its one placeholder.
        if let list = block.mcpArgs,
            !Context.areOptionArguments(list, placeholder: Context.filePlaceholder)
        {
            throw invalid(
                "\"context.mcpArgs\" must hold \"{file}\" exactly once, as a whole entry or "
                    + "as --name={file}, and otherwise only option names such as --name")
        }
        let counts = [
            ("hookSets", block.hookSets?.count), ("windows", block.windows?.count),
            ("files", block.files?.count),
        ]
        for (key, count) in counts where (count ?? 0) > Context.maxEntries {
            throw invalid("\"context.\(key)\" holds more than \(Context.maxEntries) entries")
        }
        if let text = block.managedSettings {
            // The wire's clean-path rule (no empty, `.` or `..` part), and below the agent's
            // own folder `/etc/<agent id>/`.
            let parts = text.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .map(String.init)
            guard text.hasPrefix("/"), text.utf8.count <= 256, text.hasSuffix(".json"),
                parts.count >= 3, parts[0] == "etc", parts[1] == agent,
                parts.allSatisfy({
                    !$0.isEmpty && $0 != "." && $0 != ".." && Context.isSafeArgument($0)
                })
            else {
                throw invalid(
                    "\"context.managedSettings\" is not a .json file under /etc/\(agent)/ of the "
                        + "guest")
            }
        }
        return Context(
            usage: block.usage, windows: try contextWindows(block.windows ?? []),
            mcpArgs: block.mcpArgs, hookSets: block.hookSets ?? [],
            managedSettings: block.managedSettings, files: try contextFiles(block.files ?? []),
            sift: block.sift.flatMap { Context.SiftAttach(rawValue: $0.rawValue) })
    }

    /// `files`: the ids are unique and the paths clean.
    private static func contextFiles(
        _ list: [ConfigAgentDefinition.Context.FilesItem]
    ) throws -> [AgentContextFile] {
        var seen: Set<String> = []
        return try list.enumerated().map { index, entry in
            let place = "context.files[\(index)]"
            guard let id = entry.id, seen.insert(id).inserted else {
                throw invalid("\"\(place).id\" repeats an id")
            }
            guard let path = entry.path, AgentContextFile.isCleanRelative(path) else {
                throw invalid("\"\(place).path\" is not a clean relative path")
            }
            return AgentContextFile(
                id: id, title: entry.title ?? "", base: entry.base == .home ? .home : .workspace,
                path: path, folder: entry.folder ?? false)
        }
    }

    private static func contextWindows(
        _ list: [ConfigAgentDefinition.Context.WindowsItem]
    ) throws -> [Context.Window] {
        try list.enumerated().map { index, entry in
            let window = Context.Window(
                model: entry.model ?? "", tokens: entry.tokens ?? 0,
                autoCompact: entry.autoCompact)
            guard (window.autoCompact ?? 1) <= window.tokens else {
                throw invalid(
                    "\"context.windows[\(index)].autoCompact\" is more than the window")
            }
            return window
        }
    }
}
