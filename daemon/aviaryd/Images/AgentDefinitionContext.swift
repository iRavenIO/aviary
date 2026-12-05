import AviaryKit
import Foundation

// The `context` block of an agent definition (docs/plans/context-plan.md section 4, rulings
// X5, X6, amendment C45). Everything agent-specific about the context window comes from here;
// an agent whose definition names no `sizeArgs` has no context size control.

/// One entry of `context.files` (context plan, stage 3, ruling S6): a file or folder of the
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
        /// The arguments that set the context size. `{size}` is one whole element and stands
        /// for the size, a decimal integer the daemon formats. Nil: no context size control.
        public let sizeArgs: [String]?
        /// The sizes the agent accepts. Present exactly when `sizeArgs` is.
        public let sizeRange: ClosedRange<Int>?
        /// The agent's own command that compacts, typed into its terminal (ruling X6).
        public let compactCommand: String?
        /// The agent's own command that clears the conversation (ruling X6).
        public let clearCommand: String?
        /// The arguments that name the run's MCP server file to the agent (ruling X11, amendment
        /// C46). `{file}` is one whole entry or the value of `--name={file}` and stands for the
        /// file's path in the guest. Nil: the agent has no MCP server switch.
        public let mcpArgs: [String]?
        /// Accepted and stored for a later stage (ruling X12); not used yet.
        public let hookSets: [String]
        /// Accepted and stored for a later stage (ruling X12); not used yet.
        public let managedSettings: String?
        /// The files and folders of the guest that may be listed and read (stage 3, ruling
        /// S6), at most `maxEntries`.
        public let files: [AgentContextFile]

        /// The element of `sizeArgs` that the size replaces. The only placeholder.
        public static let sizePlaceholder = "{size}"
        /// The element of `mcpArgs` that the MCP server file's path replaces.
        public static let filePlaceholder = "{file}"
        /// The most bytes in one argument of `sizeArgs` or `mcpArgs`.
        public static let maxArgumentBytes = 64
        /// The most entries of `sizeArgs`, `mcpArgs`, `windows` or `hookSets`.
        public static let maxEntries = 16
        /// The largest window or size a definition may name, in tokens.
        public static let maxTokens = 100_000_000

        /// The keys of the block.
        public static let knownKeys: Set<String> = [
            "usage", "windows", "sizeArgs", "sizeRange", "compactCommand", "clearCommand",
            "mcpArgs", "hookSets", "managedSettings", "files",
        ]
        /// The keys of one `windows` entry.
        public static let windowKeys: Set<String> = ["model", "tokens", "autoCompact"]
        /// The keys of one `files` entry.
        public static let fileKeys: Set<String> = ["id", "title", "base", "path", "folder"]

        public init(
            usage: String? = nil, windows: [Window] = [], sizeArgs: [String]? = nil,
            sizeRange: ClosedRange<Int>? = nil, compactCommand: String? = nil,
            clearCommand: String? = nil, mcpArgs: [String]? = nil, hookSets: [String] = [],
            managedSettings: String? = nil, files: [AgentContextFile] = []
        ) {
            self.usage = usage
            self.windows = windows
            self.sizeArgs = sizeArgs
            self.sizeRange = sizeRange
            self.compactCommand = compactCommand
            self.clearCommand = clearCommand
            self.mcpArgs = mcpArgs
            self.hookSets = hookSets
            self.managedSettings = managedSettings
            self.files = files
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

        /// `sizeArgs` with the decimal form of `size` in place of `{size}`, or nil when the agent
        /// takes no size or `size` is outside `sizeRange`. Only an integer reaches the list.
        public func sizeArguments(_ size: Int) -> [String]? {
            guard let sizeArgs, let sizeRange, sizeRange.contains(size) else { return nil }
            // Checked again here, so a value built without the parser is never passed.
            guard Self.areOptionArguments(sizeArgs, placeholder: Self.sizePlaceholder) else {
                return nil
            }
            let text = String(size)
            return sizeArgs.map {
                $0.contains(Self.sizePlaceholder)
                    ? $0.replacingOccurrences(of: Self.sizePlaceholder, with: text) : $0
            }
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
        /// run has an MCP allowlist (amendment C46): every entry that starts with `-`, and the
        /// name part of `--name={file}`. Empty when the agent has no `mcpArgs`.
        public var mcpSwitches: [String] {
            Self.switches(of: mcpArgs)
        }

        /// The option names of `sizeArgs`, read as `mcpSwitches` reads `mcpArgs`. A person's
        /// argument that holds one is the person's own size (review L1 of stage 4).
        public var sizeSwitches: [String] {
            Self.switches(of: sizeArgs)
        }

        /// True when one of `arguments` is a switch of `names`, in either form `--switch` or
        /// `--switch=value` (amendment C46).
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
        /// entry is an option name (`isOptionName`). Used for `sizeArgs` (`{size}`) and
        /// `mcpArgs` (`{file}`), at load and again at launch.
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

        /// True when `text` is a command of the agent's prompt: `/` and 1 to 31 ASCII letters,
        /// digits, `-` or `_`. It is typed into a terminal, so nothing else may pass.
        public static func isPromptCommand(_ text: String) -> Bool {
            let bytes = Array(text.utf8)
            guard (2...32).contains(bytes.count), bytes[0] == UInt8(ascii: "/") else {
                return false
            }
            return bytes.dropFirst().allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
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

    /// Reads and checks the `context` block. Every refusal names the key, never quotes the text.
    static func contextBlock(_ value: Any?, agent: String) throws -> Context? {
        guard let value else { return nil }
        guard let block = value as? [String: Any] else {
            throw invalid("\"context\" is not an object")
        }
        if let unknown = block.keys.filter({ !Context.knownKeys.contains($0) }).sorted().first {
            throw invalid("the key \"context.\(unknown)\" is not known")
        }
        var usage: String?
        if let raw = block["usage"] {
            guard let text = raw as? String, AgentModelValue.isValid(text) else {
                throw invalid("\"context.usage\" is not a valid name")
            }
            usage = text
        }
        let windows = try contextWindows(block["windows"])
        let sizeArgs = try contextSizeArgs(block["sizeArgs"])
        var sizeRange: ClosedRange<Int>?
        if let raw = block["sizeRange"] {
            guard let pair = raw as? [Any], pair.count == 2, let low = integer(pair[0]),
                let high = integer(pair[1]), 1 <= low, low <= high, high <= Context.maxTokens
            else {
                throw invalid("\"context.sizeRange\" must be two whole numbers, low then high")
            }
            sizeRange = low...high
        }
        guard (sizeArgs == nil) == (sizeRange == nil) else {
            throw invalid("\"context.sizeArgs\" and \"context.sizeRange\" go together")
        }
        let compact = try promptCommand(block["compactCommand"], "compactCommand")
        let clear = try promptCommand(block["clearCommand"], "clearCommand")
        var mcpArgs: [String]?
        if let raw = block["mcpArgs"] {
            let list = try strings(raw, path: "context.mcpArgs")
            // `{file}` is its one placeholder (amendment C46).
            guard Context.areOptionArguments(list, placeholder: Context.filePlaceholder) else {
                throw invalid(
                    "\"context.mcpArgs\" must hold \"{file}\" exactly once, as a whole entry or "
                        + "as --name={file}, and otherwise only option names such as --name")
            }
            mcpArgs = list
        }
        let hookSets =
            block["hookSets"] == nil ? [] : try strings(block["hookSets"], path: "context.hookSets")
        guard hookSets.count <= Context.maxEntries,
            hookSets.allSatisfy({ AgentModelValue.isValid($0) })
        else {
            throw invalid("\"context.hookSets\" holds a name that is not valid")
        }
        var managedSettings: String?
        if let raw = block["managedSettings"] {
            // The wire's clean-path rule (no empty, `.` or `..` part), and below the agent's
            // own folder `/etc/<agent id>/` (stage 3 review, L6).
            let text = raw as? String ?? ""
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
            managedSettings = text
        }
        return Context(
            usage: usage, windows: windows, sizeArgs: sizeArgs, sizeRange: sizeRange,
            compactCommand: compact, clearCommand: clear, mcpArgs: mcpArgs, hookSets: hookSets,
            managedSettings: managedSettings, files: try contextFiles(block["files"]))
    }

    /// `files`: at most 16 entries of `Context.fileKeys`; ids unique (stage 3, ruling S6).
    private static func contextFiles(_ value: Any?) throws -> [AgentContextFile] {
        guard let value else { return [] }
        guard let list = value as? [Any], list.count <= Context.maxEntries else {
            throw invalid("\"context.files\" must be a list of at most \(Context.maxEntries)")
        }
        var seen: Set<String> = []
        var files: [AgentContextFile] = []
        for (index, raw) in list.enumerated() {
            let place = "context.files[\(index)]"
            guard let entry = raw as? [String: Any] else {
                throw invalid("\"\(place)\" is not an object")
            }
            if let unknown = entry.keys.filter({ !Context.fileKeys.contains($0) }).sorted().first {
                throw invalid("the key \"\(place).\(unknown)\" is not known")
            }
            guard let id = entry["id"] as? String, AgentContextFile.isValidId(id) else {
                throw invalid("\"\(place).id\" is not 1 to 32 of a-z, 0-9 and -")
            }
            guard seen.insert(id).inserted else {
                throw invalid("\"\(place).id\" repeats the id \"\(id)\"")
            }
            guard let title = entry["title"] as? String,
                (1...AgentContextFile.maxTitleCharacters).contains(title.count)
            else { throw invalid("\"\(place).title\" is not 1 to 64 characters") }
            guard let baseText = entry["base"] as? String,
                let base = AgentContextFile.Base(rawValue: baseText)
            else { throw invalid("\"\(place).base\" is not home or workspace") }
            guard let path = entry["path"] as? String, AgentContextFile.isCleanRelative(path)
            else { throw invalid("\"\(place).path\" is not a clean relative path") }
            var folder = false
            if let raw = entry["folder"] {
                guard let flag = raw as? Bool, CFGetTypeID(raw as CFTypeRef) == CFBooleanGetTypeID()
                else {
                    throw invalid("\"\(place).folder\" is not true or false")
                }
                folder = flag
            }
            files.append(
                AgentContextFile(id: id, title: title, base: base, path: path, folder: folder))
        }
        return files
    }

    /// `sizeArgs`: 1 to 16 entries; one entry holds `{size}`, as the whole entry or as
    /// `--name={size}`; every other entry an option name (`Context.isOptionName`), so no other
    /// placeholder, no value, no shell metacharacter, no line break and no NUL.
    private static func contextSizeArgs(_ value: Any?) throws -> [String]? {
        guard let value else { return nil }
        let list = try strings(value, path: "context.sizeArgs")
        guard Context.areOptionArguments(list, placeholder: Context.sizePlaceholder) else {
            throw invalid(
                "\"context.sizeArgs\" must hold \"\(Context.sizePlaceholder)\" exactly once, as a "
                    + "whole entry or as --name=\(Context.sizePlaceholder), and otherwise only "
                    + "option names such as --name")
        }
        return list
    }

    private static func contextWindows(_ value: Any?) throws -> [Context.Window] {
        guard let value else { return [] }
        guard let list = value as? [Any], list.count <= Context.maxEntries else {
            throw invalid("\"context.windows\" is not an array of at most \(Context.maxEntries)")
        }
        return try list.enumerated().map { index, item in
            let path = "context.windows[\(index)]"
            guard let entry = item as? [String: Any] else {
                throw invalid("\"\(path)\" is not an object")
            }
            if let unknown = entry.keys.filter({ !Context.windowKeys.contains($0) }).sorted().first
            {
                throw invalid("the key \"\(path).\(unknown)\" is not known")
            }
            guard let model = entry["model"] as? String,
                AgentModelValue.isValid(model.replacingOccurrences(of: "*", with: "x"))
            else {
                throw invalid("\"\(path).model\" is not a valid model pattern")
            }
            guard let tokens = entry["tokens"].flatMap(integer),
                (1...Context.maxTokens).contains(tokens)
            else {
                throw invalid("\"\(path).tokens\" is not a whole number of tokens")
            }
            var autoCompact: Int?
            if let raw = entry["autoCompact"] {
                guard let number = integer(raw), (1...tokens).contains(number) else {
                    throw invalid("\"\(path).autoCompact\" is not a number of tokens in the window")
                }
                autoCompact = number
            }
            return Context.Window(model: model, tokens: tokens, autoCompact: autoCompact)
        }
    }

    private static func promptCommand(_ value: Any?, _ key: String) throws -> String? {
        guard let value else { return nil }
        guard let text = value as? String, Context.isPromptCommand(text) else {
            throw invalid("\"context.\(key)\" must be / and a plain command name")
        }
        return text
    }

    /// A JSON whole number, not a boolean and not a fraction.
    private static func integer(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return Int(exactly: number.doubleValue)
    }
}
