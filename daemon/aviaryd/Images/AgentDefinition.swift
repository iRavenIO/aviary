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
    ]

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

        /// The text in `resumeArgs` that the session id replaces.
        public static let sessionPlaceholder = "{session}"

        /// The keys of the object.
        public static let knownKeys: Set<String> = [
            "argv", "skipPermissionsArgs", "rootEnv", "resumeArgs", "continueArgs",
        ]

        public init(
            argv: [String], skipPermissionsArgs: [String] = [], rootEnv: [String: String] = [:],
            resumeArgs: [String]? = nil, continueArgs: [String]? = nil
        ) {
            self.argv = argv
            self.skipPermissionsArgs = skipPermissionsArgs
            self.rootEnv = rootEnv
            self.resumeArgs = resumeArgs
            self.continueArgs = continueArgs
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
        persist: [String] = [], rules: [String] = []
    ) {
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
        return AgentDefinition(
            id: try string(top, "id", path: "id"),
            name: try string(top, "name", path: "name"),
            command: try string(top, "command", path: "command"),
            install: install,
            launch: try launch(top["launch"]),
            persist: try persist(top["persist"]),
            rules: try top["rules"].map { try strings($0, path: "rules") } ?? []
        )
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
        return Launch(
            argv: argv, skipPermissionsArgs: skip, rootEnv: env, resumeArgs: resume,
            continueArgs: continued)
    }

    private static func strings(_ value: Any?, path: String) throws -> [String] {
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

    private static func invalid(_ reason: String) -> AviaryError {
        AviaryError(.internal, message: "The agent definition is not valid: \(reason).")
    }
}
