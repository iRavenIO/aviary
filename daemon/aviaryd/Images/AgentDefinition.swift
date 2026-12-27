import AviaryConfig
import AviaryKit
import Foundation

/// A built-in agent definition.
///
/// `schemas/agent-definition-v1.schema.json` says which keys a file may have and what each holds.
/// The rules a schema cannot say, such as two keys that go together, are checked here.
/// For Claude Code, `install.script` calls the seed's install script
/// `/usr/local/libexec/aviary-install-claude-code` with the version instead of
/// `npm install -g`. That script downloads the native linux-arm64 binary at
/// the version the image builder pins, checks it against the pinned SHA-256 and refuses any
/// other version, so `install.version` must equal the image builder's pin.
public struct AgentDefinition: Sendable, Equatable {
    /// The agent id, for example `claude-code`.
    public let id: String
    /// The name shown to the person.
    public let name: String
    /// The command the agent runs as.
    public let command: String
    /// How the agent enters its base image.
    public let install: Install
    /// The optional `launch` object. Nil when the definition has none.
    public let launch: Launch?
    /// The `persist` entries as written, `~/...`: files or folders below the guest
    /// home that are saved at run end and restored at the next start.
    /// Empty when the definition has none.
    public let persist: [String]
    /// The ids in `rules`: the agent's own network rules. Empty when the
    /// definition has none.
    public let rules: [String]
    /// The `context` block. Nil when
    /// the definition has none: the agent then has no context size control.
    public let context: Context?
    /// The `credentials` block: the agent's sign-in ways. Empty when the
    /// definition has none.
    public let credentials: [SignInSlot]
    /// The `decoder`: the id of the decoder the gateway uses for the agent's model
    /// traffic, for example `anthropic-messages`. Nil when the definition has none. The daemon
    /// checks it against the schema of the agent's rules.
    public let decoder: String?
    /// Where the agent guide (`AgentGuide`) is written in the VM: an
    /// absolute path, written as a root-owned system file, or `~/...`, written as a home file.
    /// Nil when the agent gets no guide.
    public let guidePath: String?
    /// Where Aviary's files for a run go.
    public let files: Files
    /// How the agent takes hooks; nil when it takes none.
    public let hooks: Hooks?
    /// The files of the agent's home that the guest fills in or joins.
    public let home: [GuestAgentForm.HomeFile]
    /// The file of this Mac that lists a person's own MCP servers for this agent, an entry of
    /// `McpSourceAllowed.files`; nil when it has none.
    public let mcpOnMac: McpSourceFile?
    /// Where the agent keeps its session files, and how the session id is read from a path. Nil
    /// when the definition does not say: Aviary then never knows which session a run used.
    public let sessions: AgentSessionPattern?
    /// The most bytes in `guidePath`.
    public static let maxGuidePathBytes = 255

    /// The most `persist` entries.
    public static let maxPersistEntries = PersistEntry.maxEntries
    /// The most bytes in one `persist` entry after `~/`.
    public static let maxPersistBytes = PersistEntry.maxRelativeBytes

    /// The program and arguments the agent starts with: `launch.argv` when present, else
    /// `[command]`.
    public var launchArgv: [String] { launch?.argv ?? [command] }

    /// How the agent takes a model, an effort level and a context size, for the checks of
    /// `setProjectSetting` and the run start.
    public var modelOptions: AgentModelOptions {
        launch?.modelOptions ?? .none
    }

    /// The `launch` object.
    public struct Launch: Sendable, Equatable {
        /// The program and its arguments.
        public let argv: [String]
        /// Arguments that skip the agent's own permission prompts.
        public let skipPermissionsArgs: [String]
        /// Variables set when the agent runs as root.
        public let rootEnv: [String: String]
        /// Variables of every run of the agent; the person's own win.
        public let environment: [String: String]
        /// Arguments that resume one session of the agent. `{session}` stands for
        /// the session id, which the daemon checks before it substitutes it. Nil when the agent
        /// cannot resume a named session.
        public let resumeArgs: [String]?
        /// Arguments that continue the agent's latest session, used when no session id is stored. Nil when the agent cannot.
        public let continueArgs: [String]?
        /// Arguments that choose the agent's model. `{model}` is one whole element
        /// and stands for the value, which `AgentModelValue.isValid` checks first. Nil when the
        /// agent takes no model setting.
        public let modelArgs: [String]?
        /// Model names the app suggests; the person may write another valid one. Empty when the
        /// definition suggests none.
        public let models: [String]
        /// Arguments that choose the agent's effort level. `{effort}` is one whole
        /// element, or the value of one element of the exact form `<key>={effort}`. Nil when the agent takes no effort setting.
        public let effortArgs: [String]?
        /// The effort levels the agent accepts; only these are ever passed. Empty exactly when
        /// `effortArgs` is nil.
        public let effortLevels: [String]
        /// Where the app reads the agent's own model list. The one allowed value
        /// is `modelListClaudeCodeInitialize`. Nil when the app offers `models` only.
        public let modelList: String?
        /// Arguments that pass the task text. `{prompt}` is the last element,
        /// whole, and right after `--`, so a prompt that starts with `-` is never read as an
        /// option. They go after every other argument. Nil when the definition names none.
        public let promptArgs: [String]?
        /// How the agent takes a task with nobody there. Nil when the agent
        /// cannot, so no run of it starts with `interaction: none`.
        public let headless: Headless?

        /// The `launch.headless` object.
        public struct Headless: Sendable, Equatable {
            /// The program and its arguments for a task, without the task.
            public let argv: [String]
            /// How the daemon reads the program's standard output.
            public let result: ResultForm

            /// Used in place of `launch.skipPermissionsArgs` for a task. Nil when the
            /// definition names none: then `launch.skipPermissionsArgs` holds here too.
            public let skipPermissionsArgs: [String]?

            /// Whether the program refuses a tool call that needs an answer when permissions are
            /// asked. False, the default: it runs the call, so asking protects nothing in a task.
            public let refusesWithoutAnswer: Bool

            public init(
                argv: [String], result: ResultForm, skipPermissionsArgs: [String]? = nil,
                refusesWithoutAnswer: Bool = false
            ) {
                self.refusesWithoutAnswer = refusesWithoutAnswer
                self.argv = argv
                self.result = result
                self.skipPermissionsArgs = skipPermissionsArgs
            }
        }

        /// The values of `launch.headless.result`.
        public enum ResultForm: String, Sendable, Equatable, CaseIterable {
            /// One JSON object: `claude -p --output-format json`.
            case claudeCodeJson = "claude-code-json"
            /// One JSON object per line: `codex exec --json`.
            case codexEvents = "codex-events"
        }

        /// The one value `modelList` may hold: the `initialize` control request of Claude Code.
        public static let modelListClaudeCodeInitialize = "claude-code-initialize"

        /// The key of an `effortArgs` element of the form `<key>={effort}`, or
        /// nil when `element` is not exactly of that form. `<key>` matches `^[a-z][a-z0-9_.]*$`,
        /// so the element is never an option and never holds a space or a second `=`.
        public static func effortKey(of element: String) -> String? {
            let suffix = "=" + effortPlaceholder
            guard element.hasSuffix(suffix) else { return nil }
            let key = element.dropLast(suffix.count)
            guard let first = key.utf8.first,
                (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(first),
                key.utf8.allSatisfy({ byte in
                    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                        || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ".")
                })
            else { return nil }
            return String(key)
        }

        /// The text in `resumeArgs` that the session id replaces.
        public static let sessionPlaceholder = "{session}"
        /// The element of `modelArgs` that the model replaces.
        public static let modelPlaceholder = "{model}"
        /// The element of `effortArgs` that the effort level replaces.
        public static let effortPlaceholder = "{effort}"
        /// The element of `promptArgs` that the task text replaces.
        public static let promptPlaceholder = "{prompt}"
        /// The element that ends the options; `promptArgs` holds it right before `{prompt}`.
        public static let endOfOptions = "--"

        public init(
            argv: [String], skipPermissionsArgs: [String] = [], rootEnv: [String: String] = [:],
            resumeArgs: [String]? = nil, continueArgs: [String]? = nil,
            modelArgs: [String]? = nil, models: [String] = [], effortArgs: [String]? = nil,
            effortLevels: [String] = [], modelList: String? = nil,
            promptArgs: [String]? = nil, headless: Headless? = nil,
            environment: [String: String] = [:]
        ) {
            self.environment = environment
            self.headless = headless
            self.promptArgs = promptArgs
            self.modelList = modelList
            self.modelArgs = modelArgs
            self.models = models
            self.effortArgs = effortArgs
            self.effortLevels = effortLevels
            self.argv = argv
            self.skipPermissionsArgs = skipPermissionsArgs
            self.rootEnv = rootEnv
            self.resumeArgs = resumeArgs
            self.continueArgs = continueArgs
        }

        /// How the agent takes a model and an effort level.
        public var modelOptions: AgentModelOptions {
            AgentModelOptions(
                modelArgs: modelArgs, models: models, effortArgs: effortArgs,
                effortLevels: effortLevels)
        }

        /// `promptArgs` with `prompt` in place of `{prompt}`, or nil when the definition names
        /// no `promptArgs`. The form is checked again here, whatever the parse checked: the
        /// prompt is always the last argument and always right after `--`.
        public func promptArguments(_ prompt: RunPrompt) -> [String]? {
            guard let promptArgs, Self.isPromptArgsForm(promptArgs),
                RunPrompt.isValid(prompt.text)
            else { return nil }
            return Array(promptArgs.dropLast()) + [prompt.text]
        }

        /// True when `list` holds no empty element, `{prompt}` exactly once in all its text, as
        /// the last element and whole, and `--` right before it.
        public static func isPromptArgsForm(_ list: [String]) -> Bool {
            let occurrences = list.reduce(0) {
                $0 + $1.components(separatedBy: promptPlaceholder).count - 1
            }
            guard list.count >= 2, occurrences == 1, !list.contains(where: \.isEmpty),
                list[list.count - 1] == promptPlaceholder,
                list[list.count - 2] == endOfOptions
            else { return false }
            return true
        }
    }

    /// The `install` block.
    public struct Install: Sendable, Equatable {
        /// The script run when the base image is built. `${version}` stands for the version.
        public let script: String
        /// The pinned version, or `unpinnedVersion` until it is pinned.
        public let version: String
        /// The command that checks the installed agent, run as a build step.
        public let verify: String

        /// The placeholder for a version that is not pinned yet.
        public static let unpinnedVersion = "<pinned>"
        /// The text in `script` that the version replaces.
        public static let versionPlaceholder = "${version}"

        public init(script: String, version: String, verify: String) {
            self.script = script
            self.version = version
            self.verify = verify
        }

        /// True when `version` is an exact version. Spec is silent on the format: numbers
        /// `major.minor.patch`, optionally followed by a `-` or `+` suffix.
        public var isPinned: Bool {
            version.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?/#) != nil
        }

        /// The install script with the pinned version in place of `${version}`. It refuses
        /// a version that is not pinned and a script that does not take the version.
        public func resolvedScript() throws -> String {
            guard isPinned else {
                throw AviaryError(
                    .imageBuildFailed,
                    message:
                        "The agent's version is not pinned (\"\(version)\"), so its base image cannot be built."
                )
            }
            guard script.contains(Self.versionPlaceholder) else {
                throw AviaryError(
                    .imageBuildFailed,
                    message:
                        "The agent's install script does not take the version, so the pinned version would not be used."
                )
            }
            return script.replacingOccurrences(of: Self.versionPlaceholder, with: version)
        }
    }

    public init(
        id: String, name: String, command: String, install: Install, launch: Launch? = nil,
        persist: [String] = [], rules: [String] = [], context: Context? = nil,
        credentials: [SignInSlot] = [], decoder: String? = nil, guidePath: String? = nil,
        sessions: AgentSessionPattern? = nil, files: Files = .none, hooks: Hooks? = nil,
        home: [GuestAgentForm.HomeFile] = [], mcpOnMac: McpSourceFile? = nil
    ) {
        self.mcpOnMac = mcpOnMac
        self.home = home
        self.files = files
        self.hooks = hooks
        self.sessions = sessions
        self.guidePath = guidePath
        self.decoder = decoder
        self.context = context
        self.credentials = credentials
        self.launch = launch
        self.persist = persist
        self.rules = rules
        self.id = id
        self.name = name
        self.command = command
        self.install = install
    }

    /// Reads a definition file, for example `Contents/Resources/agents/claude-code.json`.
    public static func load(contentsOf url: URL) throws -> AgentDefinition {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AviaryError(
                .notFound, message: "The agent definition \(url.lastPathComponent) cannot be read.")
        }
        return try decode(data)
    }

    /// Decodes a definition. A built-in definition that does not decode is a fault of the app,
    /// so the errors are `internal`.
    public static func decode(_ data: Data) throws -> AgentDefinition {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw invalid("it is not JSON")
        }
        guard object is [String: Any] else {
            throw invalid("it is not a JSON object")
        }
        if let fault = SchemaPass.agentDefinitionFault(data) { throw invalid(fault) }
        let file: ConfigAgentDefinition
        do {
            file = try JSONDecoder().decode(ConfigAgentDefinition.self, from: data)
        } catch {
            throw invalid("its values are not of the types of the schema")
        }
        let name = file.name ?? ""
        guard name.unicodeScalars.count <= McpLimits.maxAgentNameCharacters,
            name.utf8.count <= McpLimits.maxAgentNameBytes
        else {
            throw invalid(
                "\"name\" is longer than \(McpLimits.maxAgentNameCharacters) characters or "
                    + "\(McpLimits.maxAgentNameBytes) bytes")
        }
        // The schema requires these keys; the empty texts are never reached.
        let id = file.id ?? ""
        let files = try file.files.map(filesBlock) ?? .none
        let hooks = try file.hooks.map(hooksBlock)
        let home = try homeBlock(file.home ?? [])
        guard
            GuestAgentForm(files: files, hooks: hooks, home: home).data().count
                <= GuestLimits.agentFormBytes
        else {
            throw invalid("\"hooks\" and \"files\" say more than the VM can take")
        }
        return AgentDefinition(
            id: id, name: name, command: file.command ?? "",
            install: Install(
                script: file.install?.script ?? "", version: file.install?.version ?? "",
                verify: file.install?.verify ?? ""),
            launch: try file.launch.map(launch),
            persist: try persist(file.persist ?? []),
            rules: file.rules ?? [],
            context: try file.context.map { try contextBlock($0, agent: id) },
            credentials: try signInBlock(file.credentials ?? []),
            decoder: file.decoder,
            guidePath: try guidePath(file.guidePath),
            sessions: try file.sessions.map(sessionPattern),
            files: files, hooks: hooks, home: home,
            mcpOnMac: try file.mcp?.onMac.map(mcpSource)
        )
    }

    /// Reads `guidePath`: not empty, at most 255 bytes, no NUL, no `..` component, and either
    /// absolute or `~/` followed by a relative path.
    private static func guidePath(_ text: String?) throws -> String? {
        guard let text else { return nil }
        guard isValidGuidePath(text) else {
            throw invalid(
                "\"guidePath\" must be an absolute path or \"~/\" and a path, at most "
                    + "\(maxGuidePathBytes) bytes, with no \"..\" part")
        }
        return text
    }

    /// True when `text` is a path the guide may be written to.
    public static func isValidGuidePath(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= maxGuidePathBytes,
            !text.utf8.contains(0)
        else { return false }
        let relative: Substring
        if text.hasPrefix("~/") {
            relative = text.dropFirst(2)
            guard !relative.isEmpty, !relative.hasPrefix("/") else { return false }
        } else if text.hasPrefix("/") {
            relative = text.dropFirst()
            guard !relative.isEmpty else { return false }
        } else {
            return false
        }
        return !relative.split(separator: "/", omittingEmptySubsequences: false)
            .contains("..") && !relative.hasSuffix("/")
    }

    /// Reads `persist` and checks it with `PersistEntry.check`: at most 8
    /// entries, each `~/` and a clean relative path of at most 512 bytes naming a file or a
    /// folder, none twice and none below another. A refusal names the entry.
    private static func persist(_ entries: [String]) throws -> [String] {
        do {
            try PersistEntry.check(entries)
        } catch {
            throw invalid(error.description)
        }
        return entries
    }

    private static func launch(_ block: ConfigAgentDefinition.Launch) throws -> Launch {
        let argv = try program(block.argv, path: "launch.argv")
        // resume arguments must name the session exactly once, or a resume would
        // start another conversation while the run records that it resumes.
        if let resume = block.resumeArgs {
            guard occurrences(of: Launch.sessionPlaceholder, in: resume) == 1 else {
                throw invalid("\"launch.resumeArgs\" must hold \"{session}\" exactly once")
            }
        }
        if block.continueArgs?.isEmpty == true {
            throw invalid("\"launch.continueArgs\" is empty")
        }
        let modelArgs = try placeholderArgs(
            block.modelArgs, "modelArgs", Launch.modelPlaceholder)
        let models = block.models ?? []
        if !models.isEmpty, modelArgs == nil {
            throw invalid("\"launch.models\" needs \"launch.modelArgs\"")
        }
        let effortArgs = try placeholderArgs(
            block.effortArgs, "effortArgs", Launch.effortPlaceholder, prefixed: true)
        let levels = block.effortLevels ?? []
        guard (effortArgs == nil) == levels.isEmpty else {
            throw invalid(
                "\"launch.effortArgs\" and a non-empty \"launch.effortLevels\" go together")
        }
        // The reader is named by one fixed value, and only an agent that takes a
        // model has one. The schema knows the form of the name, this code knows the readers.
        if let name = block.modelList, name != Launch.modelListClaudeCodeInitialize {
            throw invalid("\"launch.modelList\" names a reader Aviary does not have")
        }
        if block.modelList != nil, modelArgs == nil {
            throw invalid("\"launch.modelList\" needs \"launch.modelArgs\"")
        }
        // The prompt is one whole last argument after `--`, never an option.
        if let promptArgs = block.promptArgs, !Launch.isPromptArgsForm(promptArgs) {
            throw invalid(
                "\"launch.promptArgs\" must end with \"\(Launch.endOfOptions)\" and "
                    + "\"\(Launch.promptPlaceholder)\", hold \"\(Launch.promptPlaceholder)\" "
                    + "exactly once and no empty string")
        }
        return Launch(
            argv: argv, skipPermissionsArgs: block.skipPermissionsArgs ?? [],
            rootEnv: block.rootEnv ?? [:], resumeArgs: block.resumeArgs,
            continueArgs: block.continueArgs, modelArgs: modelArgs, models: models,
            effortArgs: effortArgs, effortLevels: levels, modelList: block.modelList,
            promptArgs: block.promptArgs,
            headless: try block.headless.map(headless),
            environment: block.environment ?? [:])
    }

    private static func headless(
        _ block: ConfigAgentDefinition.Launch.Headless
    ) throws -> Launch.Headless {
        guard let form = block.result.flatMap(Launch.ResultForm.init(rawValue:)) else {
            throw invalid("\"launch.headless.result\" names a reader Aviary does not have")
        }
        return Launch.Headless(
            argv: try program(block.argv, path: "launch.headless.argv"), result: form,
            skipPermissionsArgs: block.skipPermissionsArgs,
            refusesWithoutAnswer: block.refusesWithoutAnswer ?? false)
    }

    private static func sessionPattern(
        _ block: ConfigAgentDefinition.Sessions
    ) throws -> AgentSessionPattern {
        guard let root = block.root, root.hasPrefix("~/"), let pattern = block.pattern,
            let made = AgentSessionPattern(root: String(root.dropFirst(2)), pattern: pattern)
        else {
            throw invalid("\"sessions\" has a root or a pattern Aviary cannot read")
        }
        return made
    }

    /// A program and its arguments: at least the program, and not a blank one.
    private static func program(_ argv: [String]?, path: String) throws -> [String] {
        guard let argv, let program = argv.first,
            !program.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw invalid("\"\(path)\" is empty or starts with a blank text")
        }
        return argv
    }

    /// Every occurrence counts, so an element holding the placeholder twice is found.
    private static func occurrences(of placeholder: String, in list: [String]) -> Int {
        list.reduce(0) { $0 + $1.components(separatedBy: placeholder).count - 1 }
    }

    /// Checks `modelArgs` or `effortArgs`: `placeholder` exactly once as a whole element, so the
    /// value is always one argument of its own and never part of another. With
    /// `prefixed` (effort only) the one placeholder may instead be the value of
    /// one element of the exact form `<key>={effort}`, where `<key>` matches
    /// `^[a-z][a-z0-9_.]*$`; the value still passes `AgentModelValue.isValid` and `effortLevels`
    /// before it is put in.
    private static func placeholderArgs(
        _ list: [String]?, _ key: String, _ placeholder: String, prefixed: Bool = false
    ) throws -> [String]? {
        guard let list else { return nil }
        let whole = list.filter { $0 == placeholder }.count
        let keyed = prefixed ? list.filter { Launch.effortKey(of: $0) != nil }.count : 0
        guard occurrences(of: placeholder, in: list) == 1, whole + keyed == 1 else {
            let form = prefixed ? " or as the value of one \"<key>=\(placeholder)\" element" : ""
            throw invalid(
                "\"launch.\(key)\" must hold \"\(placeholder)\" exactly once, as a whole element"
                    + form)
        }
        return list
    }

    static func invalid(_ reason: String) -> AviaryError {
        AviaryError(.internal, message: "The agent definition is not valid: \(reason).")
    }
}

/// The check every model name and effort level passes before it is saved and again before it
/// reaches a command line: 1 to 64 ASCII letters, digits, `.`, `-`, `_`, `[` or
/// `]`, not starting with `-`. So a value is never empty, never an option, and never holds a
/// space, `=`, a line break, NUL, a shell character or a character outside ASCII.
public enum AgentModelValue {
    /// The most bytes in a value.
    public static let maxLength = 64

    public static func isValid(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (1...maxLength).contains(bytes.count), bytes[0] != UInt8(ascii: "-") else {
            return false
        }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"):
                return true
            case UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "["),
                UInt8(ascii: "]"):
                return true
            default:
                return false
            }
        }
    }
}

/// How an agent takes a model and an effort level, from its definition's
/// `launch` block. `none` for an agent that takes neither.
public struct AgentModelOptions: Sendable, Equatable {
    public var modelArgs: [String]?
    public var models: [String]
    public var effortArgs: [String]?
    public var effortLevels: [String]

    public static let none = AgentModelOptions()

    public init(
        modelArgs: [String]? = nil, models: [String] = [], effortArgs: [String]? = nil,
        effortLevels: [String] = []
    ) {
        self.modelArgs = modelArgs
        self.models = models
        self.effortArgs = effortArgs
        self.effortLevels = effortLevels
    }

    /// True when the agent takes a model.
    public var takesModel: Bool { modelArgs != nil }
    /// True when the agent takes an effort level.
    public var takesEffort: Bool { effortArgs != nil && !effortLevels.isEmpty }

    /// `modelArgs` with `model` in place of `{model}`, or nil when the agent takes no model or
    /// the value is not valid. The check runs here again, at launch, whatever was checked when
    /// the value was saved.
    public func modelArguments(_ model: String) -> [String]? {
        guard let modelArgs, AgentModelValue.isValid(model) else { return nil }
        return modelArgs.map { $0 == AgentDefinition.Launch.modelPlaceholder ? model : $0 }
    }

    /// `effortArgs` with `effort` in place of `{effort}`, or in place of the value of a
    /// `<key>={effort}` element, or nil when the agent takes no effort or the
    /// value is not one of `effortLevels`.
    public func effortArguments(_ effort: String) -> [String]? {
        guard let effortArgs, AgentModelValue.isValid(effort), effortLevels.contains(effort) else {
            return nil
        }
        return effortArgs.map { element in
            if element == AgentDefinition.Launch.effortPlaceholder { return effort }
            if let key = AgentDefinition.Launch.effortKey(of: element) { return "\(key)=\(effort)" }
            return element
        }
    }
}
