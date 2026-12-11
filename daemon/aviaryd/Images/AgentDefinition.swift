import AviaryKit
import Foundation

/// A built-in agent definition of spec 12.1, as far as a base image build needs it.
///
/// It decodes the `install` block and the names the build uses. Every top-level key of
/// spec 12.1 is accepted; any other key is refused. The full schema check is M8.
/// For Claude Code, `install.script` calls the seed's install script
/// `/usr/local/libexec/aviary-install-claude-code` with the version instead of
/// `npm install -g` (amendment B20). That script downloads the native linux-arm64 binary at
/// the version the image builder pins, checks it against the pinned SHA-256 and refuses any
/// other version, so `install.version` must equal the image builder's pin.
public struct AgentDefinition: Sendable, Equatable {
    /// The agent id, for example `claude-code`.
    public let id: String
    /// The name shown to the person.
    public let name: String
    /// The command the agent runs as.
    public let command: String
    /// How the agent enters its base image (spec 8.3 step 5).
    public let install: Install
    /// The optional `launch` object of spec 12.1. Nil when the definition has none.
    public let launch: Launch?
    /// The `persist` entries of spec 12.1 as written, `~/...`: files or folders below the guest
    /// home that are saved at run end and restored at the next start (plan rulings T15, T16).
    /// Empty when the definition has none.
    public let persist: [String]
    /// The ids in `rules` of spec 12.1: the agent's own network rules. Empty when the
    /// definition has none.
    public let rules: [String]
    /// The `context` block of `docs/plans/context-plan.md` section 4 (amendment C45). Nil when
    /// the definition has none: the agent then has no context size control.
    public let context: Context?
    /// The `credentials` block (wave 14 ruling N1): the agent's sign-in ways. Empty when the
    /// definition has none.
    public let credentials: [SignInSlot]
    /// The `decoder` of spec 12.1: the id of the decoder the gateway uses for the agent's model
    /// traffic, for example `anthropic-messages`. Nil when the definition has none. The daemon
    /// checks it against the schema of the agent's rules (amendment C59).
    public let decoder: String?
    /// Where the agent guide (`AgentGuide`) is written in the VM (next version plan, B2): an
    /// absolute path, written as a root-owned system file, or `~/...`, written as a home file.
    /// Nil when the agent gets no guide.
    public let guidePath: String?
    /// The most bytes in `guidePath`.
    public static let maxGuidePathBytes = 255

    /// The most `persist` entries (ruling T15).
    public static let maxPersistEntries = PersistEntry.maxEntries
    /// The most bytes in one `persist` entry after `~/` (ruling T16).
    public static let maxPersistBytes = PersistEntry.maxRelativeBytes

    /// The program and arguments the agent starts with: `launch.argv` when present, else
    /// `[command]`.
    public var launchArgv: [String] { launch?.argv ?? [command] }

    /// The top-level keys of spec 12.1, with `serverTools` from the paragraph after it.
    public static let knownKeys: Set<String> = [
        "id", "name", "command", "color", "install", "launch", "guests", "credentials", "rules",
        "decoder", "hooks", "turnEnd", "configFiles", "importFromHost", "persist", "serverTools",
        "context", "guidePath",
    ]

    /// How the agent takes a model, an effort level and a context size, for the checks of
    /// `setProjectSetting` and the run start.
    public var modelOptions: AgentModelOptions {
        launch?.modelOptions ?? .none
    }

    /// The `launch` object of spec 12.1.
    public struct Launch: Sendable, Equatable {
        /// The program and its arguments.
        public let argv: [String]
        /// Arguments that skip the agent's own permission prompts.
        public let skipPermissionsArgs: [String]
        /// Variables set when the agent runs as root.
        public let rootEnv: [String: String]
        /// Arguments that resume one session of the agent (ruling E81). `{session}` stands for
        /// the session id, which the daemon checks before it substitutes it. Nil when the agent
        /// cannot resume a named session.
        public let resumeArgs: [String]?
        /// Arguments that continue the agent's latest session, used when no session id is stored
        /// (ruling E81). Nil when the agent cannot.
        public let continueArgs: [String]?
        /// Arguments that choose the agent's model (amendment C33). `{model}` is one whole element
        /// and stands for the value, which `AgentModelValue.isValid` checks first. Nil when the
        /// agent takes no model setting.
        public let modelArgs: [String]?
        /// Model names the app suggests; the person may write another valid one. Empty when the
        /// definition suggests none.
        public let models: [String]
        /// Arguments that choose the agent's effort level (amendment C33). `{effort}` is one whole
        /// element, or the value of one element of the exact form `<key>={effort}` (amendment
        /// C59). Nil when the agent takes no effort setting.
        public let effortArgs: [String]?
        /// The effort levels the agent accepts; only these are ever passed. Empty exactly when
        /// `effortArgs` is nil.
        public let effortLevels: [String]
        /// Where the app reads the agent's own model list (plan ruling I1). The one allowed value
        /// is `modelListClaudeCodeInitialize`. Nil when the app offers `models` only.
        public let modelList: String?
        /// How the agent names its session files in the guest, for the session finder
        /// (amendment C59). `claudeProjects` when the definition names none.
        public let sessionLayout: SessionLayout
        /// Arguments that pass the task text (amendment C69). `{prompt}` is the last element,
        /// whole, and right after `--`, so a prompt that starts with `-` is never read as an
        /// option. They go after every other argument. Nil when the definition names none.
        public let promptArgs: [String]?

        /// The one value `modelList` may hold: the `initialize` control request of Claude Code.
        public static let modelListClaudeCodeInitialize = "claude-code-initialize"

        /// The values of `launch.sessionLayout` (amendment C59).
        public enum SessionLayout: String, Sendable, Equatable, CaseIterable {
            /// `~/.claude/projects/<project>/<uuid>.jsonl`, the Claude Code layout.
            case claudeProjects = "claude-projects"
            /// `~/.codex/sessions/<yyyy>/<mm>/<dd>/rollout-<stamp>-<uuid>.jsonl`, the Codex layout.
            case codexRollouts = "codex-rollouts"
        }

        /// The key of an `effortArgs` element of the form `<key>={effort}` (amendment C59), or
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

        /// The keys of the object.
        public static let knownKeys: Set<String> = [
            "argv", "skipPermissionsArgs", "rootEnv", "resumeArgs", "continueArgs", "modelArgs",
            "models", "effortArgs", "effortLevels", "modelList", "sessionLayout", "promptArgs",
        ]

        public init(
            argv: [String], skipPermissionsArgs: [String] = [], rootEnv: [String: String] = [:],
            resumeArgs: [String]? = nil, continueArgs: [String]? = nil,
            modelArgs: [String]? = nil, models: [String] = [], effortArgs: [String]? = nil,
            effortLevels: [String] = [], modelList: String? = nil,
            sessionLayout: SessionLayout = .claudeProjects, promptArgs: [String]? = nil
        ) {
            self.promptArgs = promptArgs
            self.modelList = modelList
            self.sessionLayout = sessionLayout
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

    /// The `install` block of spec 12.1.
    public struct Install: Sendable, Equatable {
        /// The script run when the base image is built. `${version}` stands for the version.
        public let script: String
        /// The pinned version, or `unpinnedVersion` until it is pinned.
        public let version: String
        /// The command that checks the installed agent, run as a build step.
        public let verify: String

        /// The keys of the block.
        public static let knownKeys: Set<String> = ["script", "version", "verify"]
        /// The placeholder spec 12.1 writes for a version that is not pinned yet.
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
        credentials: [SignInSlot] = [], decoder: String? = nil, guidePath: String? = nil
    ) {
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
        guard let top = object as? [String: Any] else {
            throw invalid("it is not a JSON object")
        }
        if let unknown = top.keys.filter({ !knownKeys.contains($0) }).sorted().first {
            throw invalid("the key \"\(unknown)\" is not known")
        }
        guard let block = top["install"] as? [String: Any] else {
            throw invalid("\"install\" is missing or not an object")
        }
        if let unknown = block.keys.filter({ !Install.knownKeys.contains($0) }).sorted().first {
            throw invalid("the key \"install.\(unknown)\" is not known")
        }
        let install = Install(
            script: try string(block, "script", path: "install.script"),
            version: try string(block, "version", path: "install.version"),
            verify: try string(block, "verify", path: "install.verify")
        )
        let id = try string(top, "id", path: "id")
        return AgentDefinition(
            id: id,
            name: try string(top, "name", path: "name"),
            command: try string(top, "command", path: "command"),
            install: install,
            launch: try launch(top["launch"]),
            persist: try persist(top["persist"]),
            rules: try top["rules"].map { try strings($0, path: "rules") } ?? [],
            context: try contextBlock(top["context"], agent: id),
            credentials: try signInBlock(top["credentials"]),
            decoder: try decoderId(top["decoder"]),
            guidePath: try guidePath(top["guidePath"])
        )
    }

    /// Reads `guidePath`: not empty, at most 255 bytes, no NUL, no `..` component, and either
    /// absolute or `~/` followed by a relative path.
    private static func guidePath(_ value: Any?) throws -> String? {
        guard let value else { return nil }
        guard let text = value as? String, isValidGuidePath(text) else {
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

    /// Reads `decoder`: 1 to 64 lowercase letters, digits and hyphens, starting with a letter.
    /// Spec is silent on the format; this is the form of the rule and schema ids.
    private static func decoderId(_ value: Any?) throws -> String? {
        guard let value else { return nil }
        guard let text = value as? String, let first = text.utf8.first,
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(first), text.utf8.count <= 64,
            text.utf8.allSatisfy({ byte in
                (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-")
            })
        else {
            throw invalid(
                "\"decoder\" must be 1 to 64 lowercase letters, digits and hyphens, starting with a letter"
            )
        }
        return text
    }

    /// Reads `persist` and checks it with `PersistEntry.check` (plan ruling T16): at most 8
    /// entries, each `~/` and a clean relative path of at most 512 bytes naming a file or a
    /// folder, none twice and none below another. A refusal names the entry.
    private static func persist(_ value: Any?) throws -> [String] {
        guard let value else { return [] }
        let entries = try strings(value, path: "persist")
        do {
            try PersistEntry.check(entries)
        } catch {
            throw invalid(error.description)
        }
        return entries
    }

    private static func launch(_ value: Any?) throws -> Launch? {
        guard let value else { return nil }
        guard let block = value as? [String: Any] else {
            throw invalid("\"launch\" is not an object")
        }
        if let unknown = block.keys.filter({ !Launch.knownKeys.contains($0) }).sorted().first {
            throw invalid("the key \"launch.\(unknown)\" is not known")
        }
        let argv = try strings(block["argv"], path: "launch.argv")
        guard let program = argv.first, !argv.contains(where: \.isEmpty),
            !program.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw invalid("\"launch.argv\" is missing, empty or holds an empty string")
        }
        var env: [String: String] = [:]
        if let raw = block["rootEnv"] {
            guard let object = raw as? [String: Any] else {
                throw invalid("\"launch.rootEnv\" is not an object")
            }
            for (key, item) in object {
                guard let text = item as? String else {
                    throw invalid("\"launch.rootEnv.\(key)\" is not a string")
                }
                env[key] = text
            }
        }
        let skip =
            block["skipPermissionsArgs"] == nil
            ? [] : try strings(block["skipPermissionsArgs"], path: "launch.skipPermissionsArgs")
        let resume =
            block["resumeArgs"] == nil
            ? nil : try strings(block["resumeArgs"], path: "launch.resumeArgs")
        // Review L3: resume arguments must name the session exactly once, or a resume would
        // start another conversation while the run records that it resumes.
        if let resume {
            let count = resume.reduce(0) { $0 + $1.components(separatedBy: "{session}").count - 1 }
            guard count == 1 else {
                throw invalid("\"launch.resumeArgs\" must hold \"{session}\" exactly once")
            }
        }
        let continued =
            block["continueArgs"] == nil
            ? nil : try strings(block["continueArgs"], path: "launch.continueArgs")
        if let continued, continued.isEmpty || continued.contains(where: \.isEmpty) {
            throw invalid("\"launch.continueArgs\" is empty or holds an empty string")
        }
        let modelArgs = try placeholderArgs(block, "modelArgs", Launch.modelPlaceholder)
        let models =
            block["models"] == nil ? [] : try strings(block["models"], path: "launch.models")
        if let bad = models.first(where: { !AgentModelValue.isValid($0) }) {
            throw invalid("\"launch.models\" holds \"\(bad)\", which is not a valid model name")
        }
        if !models.isEmpty, modelArgs == nil {
            throw invalid("\"launch.models\" needs \"launch.modelArgs\"")
        }
        let effortArgs = try placeholderArgs(
            block, "effortArgs", Launch.effortPlaceholder, prefixed: true)
        let levels =
            block["effortLevels"] == nil
            ? [] : try strings(block["effortLevels"], path: "launch.effortLevels")
        if let bad = levels.first(where: { !AgentModelValue.isValid($0) }) {
            throw invalid("\"launch.effortLevels\" holds \"\(bad)\", which is not a valid level")
        }
        guard (effortArgs == nil) == levels.isEmpty else {
            throw invalid(
                "\"launch.effortArgs\" and a non-empty \"launch.effortLevels\" go together")
        }
        // Plan ruling I1: the reader is named by one fixed value, and only an agent that takes a
        // model has one.
        var modelList: String?
        if let raw = block["modelList"] {
            guard let text = raw as? String, text == Launch.modelListClaudeCodeInitialize else {
                throw invalid(
                    "\"launch.modelList\" must be \"\(Launch.modelListClaudeCodeInitialize)\"")
            }
            guard modelArgs != nil else {
                throw invalid("\"launch.modelList\" needs \"launch.modelArgs\"")
            }
            modelList = text
        }
        var layout = Launch.SessionLayout.claudeProjects
        if let raw = block["sessionLayout"] {
            guard let text = raw as? String, let known = Launch.SessionLayout(rawValue: text) else {
                throw invalid(
                    "\"launch.sessionLayout\" must be one of "
                        + Launch.SessionLayout.allCases.map { "\"\($0.rawValue)\"" }.joined(
                            separator: ", "))
            }
            layout = known
        }
        // Amendment C69: the prompt is one whole last argument after `--`, never an option.
        var promptArgs: [String]?
        if block["promptArgs"] != nil {
            let list = try strings(block["promptArgs"], path: "launch.promptArgs")
            guard Launch.isPromptArgsForm(list) else {
                throw invalid(
                    "\"launch.promptArgs\" must end with \"\(Launch.endOfOptions)\" and "
                        + "\"\(Launch.promptPlaceholder)\", hold \"\(Launch.promptPlaceholder)\" "
                        + "exactly once and no empty string")
            }
            promptArgs = list
        }
        return Launch(
            argv: argv, skipPermissionsArgs: skip, rootEnv: env, resumeArgs: resume,
            continueArgs: continued, modelArgs: modelArgs, models: models, effortArgs: effortArgs,
            effortLevels: levels, modelList: modelList, sessionLayout: layout,
            promptArgs: promptArgs)
    }

    /// Reads `modelArgs` or `effortArgs`: no empty element, and `placeholder` exactly once as a
    /// whole element, so the value is always one argument of its own and never part of another
    /// (amendment C33). With `prefixed` (effort only, amendment C59) the one placeholder may
    /// instead be the value of one element of the exact form `<key>={effort}`, where `<key>`
    /// matches `^[a-z][a-z0-9_.]*$`; the value still passes `AgentModelValue.isValid` and
    /// `effortLevels` before it is put in.
    private static func placeholderArgs(
        _ block: [String: Any], _ key: String, _ placeholder: String, prefixed: Bool = false
    ) throws -> [String]? {
        guard block[key] != nil else { return nil }
        let list = try strings(block[key], path: "launch.\(key)")
        // Every occurrence counts, so an element holding the placeholder twice is refused.
        let occurrences = list.reduce(0) { $0 + $1.components(separatedBy: placeholder).count - 1 }
        let whole = list.filter { $0 == placeholder }.count
        let keyed = prefixed ? list.filter { Launch.effortKey(of: $0) != nil }.count : 0
        guard !list.contains(where: \.isEmpty), occurrences == 1, whole + keyed == 1 else {
            let form = prefixed ? " or as the value of one \"<key>=\(placeholder)\" element" : ""
            throw invalid(
                "\"launch.\(key)\" must hold \"\(placeholder)\" exactly once, as a whole element"
                    + "\(form), and no empty string")
        }
        return list
    }

    static func strings(_ value: Any?, path: String) throws -> [String] {
        guard let list = value as? [Any] else {
            throw invalid("\"\(path)\" is missing or not an array")
        }
        return try list.map {
            guard let text = $0 as? String else {
                throw invalid("\"\(path)\" holds a value that is not a string")
            }
            return text
        }
    }

    private static func string(_ object: [String: Any], _ key: String, path: String) throws
        -> String
    {
        guard let value = object[key] as? String,
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw invalid("\"\(path)\" is missing, empty or not a string")
        }
        return value
    }

    static func invalid(_ reason: String) -> AviaryError {
        AviaryError(.internal, message: "The agent definition is not valid: \(reason).")
    }
}

/// The check every model name and effort level passes before it is saved and again before it
/// reaches a command line (amendment C33): 1 to 64 ASCII letters, digits, `.`, `-`, `_`, `[` or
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

/// How an agent takes a model and an effort level (amendment C33), from its definition's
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
    /// `<key>={effort}` element (amendment C59), or nil when the agent takes no effort or the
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
