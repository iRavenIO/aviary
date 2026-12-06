// Generated from schemas/ by aviary-schemagen (tools/schemagen). Do not edit.
// Change a schema, then run `make schemas-write`; `make schemas` fails while this
// file differs from what the schemas generate.

// MARK: - Support types

/// A configuration file kind of spec 13.2.
public enum ConfigKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case agent = "Agent"
    case baseImage = "BaseImage"
    case global = "Global"
    case project = "Project"
}

/// One key path of a configuration kind, as the schemas define it.
public struct ConfigKeyInfo: Sendable, Equatable, Hashable {
    /// The key class of spec 13.2: image keys are build settings, run keys run settings.
    public enum KeyClass: String, Sendable, Equatable, Hashable, CaseIterable {
        case run
        case image
    }

    /// A level of spec 13.4 that may set the key.
    public enum Level: String, Sendable, Equatable, Hashable, CaseIterable {
        case global = "G"
        case agent = "A"
        case project = "P"
        case run = "R"
    }

    /// The dotted key path, such as `run.network.mode`; `*` stands for any key of a map.
    public let path: String
    /// `x-aviary-class`, or nil for keys outside the run and image sections.
    public let keyClass: KeyClass?
    /// `x-aviary-levels`, in the order G, A, P, R; empty when the schema gives none.
    public let levels: [Level]
    /// The schema's `default`, or nil when it gives none.
    public let defaultValue: JSONValue?
    /// `x-aviary-hint`, the fix hint of a validation error.
    public let hint: String?

    public init(
        path: String,
        keyClass: KeyClass?,
        levels: [Level],
        defaultValue: JSONValue?,
        hint: String?
    ) {
        self.path = path
        self.keyClass = keyClass
        self.levels = levels
        self.defaultValue = defaultValue
        self.hint = hint
    }
}

/// An object whose members the schema leaves open (`additionalProperties: true`), such as
/// the `definition` of an Agent file. Its members stay untyped JSON.
public struct ConfigOpenObject: Codable, Sendable, Equatable, Hashable {
    public var members: [String: JSONValue]

    public init(members: [String: JSONValue] = [:]) {
        self.members = members
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: ConfigMemberKey.self)
        var members: [String: JSONValue] = [:]
        for key in container.allKeys {
            members[key.stringValue] = try container.decode(ConfigJSONBox.self, forKey: key).value
        }
        self.members = members
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: ConfigMemberKey.self)
        for key in members.keys.sorted() {
            if let value = members[key] {
                try container.encode(ConfigJSONBox(value), forKey: ConfigMemberKey(key))
            }
        }
    }
}

/// A coding key for any member name.
private struct ConfigMemberKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ name: String) {
        self.stringValue = name
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

/// Codable form of a `JSONValue`.
private struct ConfigJSONBox: Codable {
    let value: JSONValue

    init(_ value: JSONValue) {
        self.value = value
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = .null
        } else if let bool = try? container.decode(Bool.self) {
            value = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            value = .number(number)
        } else if let string = try? container.decode(String.self) {
            value = .string(string)
        } else if let array = try? container.decode([ConfigJSONBox].self) {
            value = .array(array.map(\.value))
        } else {
            let object = try container.decode([String: ConfigJSONBox].self)
            value = .object(object.mapValues(\.value))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case .null: try container.encodeNil()
        case .bool(let bool): try container.encode(bool)
        case .number(let number): try container.encode(number)
        case .string(let string): try container.encode(string)
        case .array(let array): try container.encode(array.map(ConfigJSONBox.init))
        case .object(let object): try container.encode(object.mapValues(ConfigJSONBox.init))
        }
    }
}

// MARK: - Configuration types

/// An Agent file, ~/.aviary/agents/<agent-id>.yaml: the Agent level (A) of 13.3 for one agent, and
/// a custom agent's definition (section 12.2). Version 1 refuses this kind (ADR 0006).
///
/// Schema: config-agent-v1.schema.json#.
public struct ConfigAgent: Codable, Sendable, Equatable, Hashable {
    public var baseImage: ConfigAgent.BaseImage?
    /// A custom agent's definition (custom agents only). Left open here: its schema is
    /// agent-definition.schema.json (section 12.1, 15.3), milestone M8.
    public var definition: ConfigOpenObject?
    /// Equal to the file name without .yaml; checked in the meaning pass.
    public var id: String?
    public var kind: String?
    /// The run section shared by every kind. Each key carries the levels of 13.4 that may set it; a
    /// key set at another level is refused after the schema pass.
    public var run: ConfigRun?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?

    public init(
        baseImage: ConfigAgent.BaseImage? = nil,
        definition: ConfigOpenObject? = nil,
        id: String? = nil,
        kind: String? = nil,
        run: ConfigRun? = nil,
        schema: Int? = nil
    ) {
        self.baseImage = baseImage
        self.definition = definition
        self.id = id
        self.kind = kind
        self.run = run
        self.schema = schema
    }

    /// Schema: config-agent-v1.schema.json#/properties/baseImage.
    public struct BaseImage: Codable, Sendable, Equatable, Hashable {
        /// Spec is silent on the form of baseImage: 12.2 says only that it pins a base image
        /// version. Read as a version number, in the same form as run.image.version.
        public var version: Int?

        public init(
            version: Int? = nil
        ) {
            self.version = version
        }
    }
}

/// The auto level of each advice domain (context plan section 10 B). The highest level that sets a
/// key wins.
///
/// Schema: defs-v1.schema.json#/$defs/auto.
public struct ConfigAuto: Codable, Sendable, Equatable, Hashable {
    /// What Aviary does with advice on the context: the MCP servers a run needs, the autocompact
    /// mark, when to hand off to a fresh run.
    public var context: ConfigAutoLevel?
    /// What Aviary does with advice on memory: the files imported from the Mac, large files, skills
    /// never used.
    public var memory: ConfigAutoLevel?
    /// What Aviary does with advice on the model and effort level, chosen only from the agent
    /// definition's lists. apply: with run.agent.model auto, the model is picked at start only;
    /// refused for an agent whose definition lists no models (amendment C69).
    public var model: ConfigAutoLevel?
    /// What makes the advice: rules, or the local model on the Mac, which falls back to rules when
    /// it is not available.
    public var provider: ConfigAuto.Provider?

    public init(
        context: ConfigAutoLevel? = nil,
        memory: ConfigAutoLevel? = nil,
        model: ConfigAutoLevel? = nil,
        provider: ConfigAuto.Provider? = nil
    ) {
        self.context = context
        self.memory = memory
        self.model = model
        self.provider = provider
    }

    /// What makes the advice: rules, or the local model on the Mac, which falls back to rules when
    /// it is not available.
    ///
    /// Schema: defs-v1.schema.json#/$defs/auto/properties/provider.
    public enum Provider: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case rules
        case localModel = "local-model"
    }
}

/// off: Aviary shows data only. suggest: Aviary shows a suggestion and nothing changes without a
/// click. apply: Aviary applies it with one-click undo; version 1 refuses apply until its own
/// amendment (amendment C45).
///
/// Schema: defs-v1.schema.json#/$defs/autoLevel.
public enum ConfigAutoLevel: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case off
    case suggest
    case apply
}

/// A BaseImage file, ~/.aviary/bases/<base-name>.yaml: a base definition shared by several
/// projects, which name it in image.base. Every key is a build setting. Version 1 refuses this kind
/// (ADR 0006). Spec is silent on which keys of image are the provisioning keys; read as the keys of
/// the Provision step of 8.4 (packages, runtimes, tools, users, env, files, steps), so verify,
/// build.network and the platform keys (os, distro, arch, base, disk, rosetta) are not here. Spec
/// is silent on which keys are required; name, os and from are, because the example of 13.5 sets
/// them and the meaning pass needs the OS and the starting point.
///
/// Schema: config-baseimage-v1.schema.json#.
public struct ConfigBaseImage: Codable, Sendable, Equatable, Hashable {
    /// The agents a base image is built for from this definition. Spec is silent on what an absent
    /// list means.
    public var agents: [String]?
    /// Written to /etc/environment.
    public var env: [String: String]?
    /// Copied at build time; from can't be inside a project.
    public var files: [ConfigImage.FilesItem]?
    /// The base definition this one starts from: ubuntu-24.04, a macOS base made by the wizard, or
    /// another BaseImage file. Same pattern as image.base.
    public var from: String?
    public var kind: String?
    /// The base definition name that image.base refers to; equal to the file name without .yaml.
    /// Same pattern as image.base.
    public var name: String?
    public var os: ConfigGuestOS?
    /// Package names, optionally name=version.
    public var packages: ConfigImage.Packages?
    /// Map of mise tool names to exact versions.
    public var runtimes: [String: String]?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?
    /// Run as root, in order.
    public var steps: [ConfigImage.StepsItem]?
    /// $DOWNLOAD holds the downloaded file's path.
    public var tools: [ConfigImage.ToolsItem]?
    /// agent and root always exist.
    public var users: [ConfigImage.UsersItem]?

    public init(
        agents: [String]? = nil,
        env: [String: String]? = nil,
        files: [ConfigImage.FilesItem]? = nil,
        from: String? = nil,
        kind: String? = nil,
        name: String? = nil,
        os: ConfigGuestOS? = nil,
        packages: ConfigImage.Packages? = nil,
        runtimes: [String: String]? = nil,
        schema: Int? = nil,
        steps: [ConfigImage.StepsItem]? = nil,
        tools: [ConfigImage.ToolsItem]? = nil,
        users: [ConfigImage.UsersItem]? = nil
    ) {
        self.agents = agents
        self.env = env
        self.files = files
        self.from = from
        self.kind = kind
        self.name = name
        self.os = os
        self.packages = packages
        self.runtimes = runtimes
        self.schema = schema
        self.steps = steps
        self.tools = tools
        self.users = users
    }
}

/// Schema: defs-v1.schema.json#/$defs/changeApply.
public enum ConfigChangeApply: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case manual
    case automatic
}

/// turn-end is reserved and refused in version 1.
///
/// Schema: defs-v1.schema.json#/$defs/changeReview.
public enum ConfigChangeReview: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case runEnd = "run-end"
    case turnEnd = "turn-end"
}

/// Schema: defs-v1.schema.json#/$defs/filesystemMode.
public enum ConfigFilesystemMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case isolated
    case direct
}

/// The Global file, ~/.aviary/config.yaml.
///
/// Schema: config-global-v1.schema.json#.
public struct ConfigGlobal: Codable, Sendable, Equatable, Hashable {
    public var advanced: ConfigGlobal.Advanced?
    /// One entry per agent id, such as claude-code, codex or droid.
    public var agents: [String: ConfigGlobal.AgentsEntry]?
    public var app: ConfigGlobal.App?
    /// The auto level of each advice domain (context plan section 10 B). The highest level that
    /// sets a key wins.
    public var auto: ConfigAuto?
    public var images: ConfigGlobal.Images?
    public var integrations: ConfigGlobal.Integrations?
    public var kind: String?
    /// The way each MCP server of the Mac reaches a run (amendment C71).
    public var mcp: ConfigMcp?
    /// The run section shared by every kind. Each key carries the levels of 13.4 that may set it; a
    /// key set at another level is refused after the schema pass.
    public var run: ConfigRun?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?
    public var security: ConfigGlobal.Security?
    public var storage: ConfigGlobal.Storage?
    public var vm: ConfigGlobal.Vm?

    public init(
        advanced: ConfigGlobal.Advanced? = nil,
        agents: [String: ConfigGlobal.AgentsEntry]? = nil,
        app: ConfigGlobal.App? = nil,
        auto: ConfigAuto? = nil,
        images: ConfigGlobal.Images? = nil,
        integrations: ConfigGlobal.Integrations? = nil,
        kind: String? = nil,
        mcp: ConfigMcp? = nil,
        run: ConfigRun? = nil,
        schema: Int? = nil,
        security: ConfigGlobal.Security? = nil,
        storage: ConfigGlobal.Storage? = nil,
        vm: ConfigGlobal.Vm? = nil
    ) {
        self.advanced = advanced
        self.agents = agents
        self.app = app
        self.auto = auto
        self.images = images
        self.integrations = integrations
        self.kind = kind
        self.mcp = mcp
        self.run = run
        self.schema = schema
        self.security = security
        self.storage = storage
        self.vm = vm
    }

    /// Schema: config-global-v1.schema.json#/properties/advanced.
    public struct Advanced: Codable, Sendable, Equatable, Hashable {
        public var keepVM: Bool?
        public var logLevel: ConfigGlobal.Advanced.LogLevel?

        public init(
            keepVM: Bool? = nil,
            logLevel: ConfigGlobal.Advanced.LogLevel? = nil
        ) {
            self.keepVM = keepVM
            self.logLevel = logLevel
        }

        /// Schema: config-global-v1.schema.json#/properties/advanced/properties/logLevel.
        public enum LogLevel: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case error
            case warning
            case info
            case debug
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/agents/additionalProperties.
    public struct AgentsEntry: Codable, Sendable, Equatable, Hashable {
        public var enabled: Bool?

        public init(
            enabled: Bool? = nil
        ) {
            self.enabled = enabled
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/app.
    public struct App: Codable, Sendable, Equatable, Hashable {
        public var banner: Bool?
        public var launchAtLogin: Bool?
        public var menuBarIcon: Bool?
        public var terminalApp: ConfigGlobal.App.TerminalApp?

        public init(
            banner: Bool? = nil,
            launchAtLogin: Bool? = nil,
            menuBarIcon: Bool? = nil,
            terminalApp: ConfigGlobal.App.TerminalApp? = nil
        ) {
            self.banner = banner
            self.launchAtLogin = launchAtLogin
            self.menuBarIcon = menuBarIcon
            self.terminalApp = terminalApp
        }

        /// Schema: config-global-v1.schema.json#/properties/app/properties/terminalApp.
        public enum TerminalApp: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case terminal
            case iterm2
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/images.
    public struct Images: Codable, Sendable, Equatable, Hashable {
        public var autoRebuild: Bool?
        public var concurrentBuilds: Int?
        public var keepVersions: Int?
        public var maxAgeDays: Int?

        public init(
            autoRebuild: Bool? = nil,
            concurrentBuilds: Int? = nil,
            keepVersions: Int? = nil,
            maxAgeDays: Int? = nil
        ) {
            self.autoRebuild = autoRebuild
            self.concurrentBuilds = concurrentBuilds
            self.keepVersions = keepVersions
            self.maxAgeDays = maxAgeDays
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/integrations.
    public struct Integrations: Codable, Sendable, Equatable, Hashable {
        /// Absent means events are not forwarded.
        public var otlpEndpoint: String?

        public init(
            otlpEndpoint: String? = nil
        ) {
            self.otlpEndpoint = otlpEndpoint
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/security.
    public struct Security: Codable, Sendable, Equatable, Hashable {
        public var canaries: Bool?
        public var pauseOnCanary: Bool?
        public var terminalFilter: Bool?

        public init(
            canaries: Bool? = nil,
            pauseOnCanary: Bool? = nil,
            terminalFilter: Bool? = nil
        ) {
            self.canaries = canaries
            self.pauseOnCanary = pauseOnCanary
            self.terminalFilter = terminalFilter
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/storage.
    public struct Storage: Codable, Sendable, Equatable, Hashable {
        public var bodyRetentionDays: Int?
        /// 0 keeps runs forever.
        public var keepRunsDays: Int?
        public var root: String?
        public var undoRetentionDays: Int?
        public var workspaceRetentionDays: Int?

        public init(
            bodyRetentionDays: Int? = nil,
            keepRunsDays: Int? = nil,
            root: String? = nil,
            undoRetentionDays: Int? = nil,
            workspaceRetentionDays: Int? = nil
        ) {
            self.bodyRetentionDays = bodyRetentionDays
            self.keepRunsDays = keepRunsDays
            self.root = root
            self.undoRetentionDays = undoRetentionDays
            self.workspaceRetentionDays = workspaceRetentionDays
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/vm.
    public struct Vm: Codable, Sendable, Equatable, Hashable {
        public var memoryBudgetPercent: Int?
        /// Section 8.11. Amendment B7: the built-in standard profile's memory is the smaller of
        /// 12GB and 40% of physical memory.
        public var profiles: [String: ConfigGlobal.Vm.ProfilesEntry]?
        public var warm: ConfigGlobal.Vm.Warm?

        public init(
            memoryBudgetPercent: Int? = nil,
            profiles: [String: ConfigGlobal.Vm.ProfilesEntry]? = nil,
            warm: ConfigGlobal.Vm.Warm? = nil
        ) {
            self.memoryBudgetPercent = memoryBudgetPercent
            self.profiles = profiles
            self.warm = warm
        }

        /// Schema:
        /// config-global-v1.schema.json#/properties/vm/properties/profiles/additionalProperties.
        public struct ProfilesEntry: Codable, Sendable, Equatable, Hashable {
            public var cpus: Int?
            /// Binary units: 1 MB is 1024 * 1024 bytes, 1 GB is 1024 MB. Units are case-sensitive;
            /// one optional space before the unit.
            public var memory: String?

            public init(
                cpus: Int? = nil,
                memory: String? = nil
            ) {
                self.cpus = cpus
                self.memory = memory
            }
        }

        /// Schema: config-global-v1.schema.json#/properties/vm/properties/warm.
        public struct Warm: Codable, Sendable, Equatable, Hashable {
            public var linux: Int?
            public var macos: Int?

            public init(
                linux: Int? = nil,
                macos: Int? = nil
            ) {
                self.linux = linux
                self.macos = macos
            }
        }
    }
}

/// Schema: defs-v1.schema.json#/$defs/guestOS.
public enum ConfigGuestOS: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case linux
    case macos
}

/// Build settings, set only in a Project or BaseImage file.
///
/// Schema: defs-v1.schema.json#/$defs/image.
public struct ConfigImage: Codable, Sendable, Equatable, Hashable {
    /// The only VM architecture; x86-64 binaries need image.rosetta.
    public var arch: ConfigImage.Arch?
    /// A base definition name; its OS must equal image.os. Default: ubuntu-24.04, or the default
    /// macOS base.
    public var base: String?
    public var build: ConfigImage.Build?
    /// Binary units: 1 MB is 1024 * 1024 bytes, 1 GB is 1024 MB. Units are case-sensitive; one
    /// optional space before the unit.
    public var disk: String?
    /// Linux only.
    public var distro: ConfigImage.Distro?
    /// Written to /etc/environment.
    public var env: [String: String]?
    /// Copied at build time; from can't be inside a project.
    public var files: [ConfigImage.FilesItem]?
    public var os: ConfigGuestOS?
    /// Package names, optionally name=version.
    public var packages: ConfigImage.Packages?
    /// Linux only.
    public var rosetta: Bool?
    /// Map of mise tool names to exact versions.
    public var runtimes: [String: String]?
    /// Run as root, in order.
    public var steps: [ConfigImage.StepsItem]?
    /// $DOWNLOAD holds the downloaded file's path.
    public var tools: [ConfigImage.ToolsItem]?
    /// agent and root always exist.
    public var users: [ConfigImage.UsersItem]?
    public var verify: [String]?

    public init(
        arch: ConfigImage.Arch? = nil,
        base: String? = nil,
        build: ConfigImage.Build? = nil,
        disk: String? = nil,
        distro: ConfigImage.Distro? = nil,
        env: [String: String]? = nil,
        files: [ConfigImage.FilesItem]? = nil,
        os: ConfigGuestOS? = nil,
        packages: ConfigImage.Packages? = nil,
        rosetta: Bool? = nil,
        runtimes: [String: String]? = nil,
        steps: [ConfigImage.StepsItem]? = nil,
        tools: [ConfigImage.ToolsItem]? = nil,
        users: [ConfigImage.UsersItem]? = nil,
        verify: [String]? = nil
    ) {
        self.arch = arch
        self.base = base
        self.build = build
        self.disk = disk
        self.distro = distro
        self.env = env
        self.files = files
        self.os = os
        self.packages = packages
        self.rosetta = rosetta
        self.runtimes = runtimes
        self.steps = steps
        self.tools = tools
        self.users = users
        self.verify = verify
    }

    /// The only VM architecture; x86-64 binaries need image.rosetta.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/arch.
    public enum Arch: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case arm64
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/build.
    public struct Build: Codable, Sendable, Equatable, Hashable {
        /// mode and allow as for runs. Defaults add the OS archive and the hosts of runtimes and
        /// tools.
        public var network: ConfigImage.Build.Network?

        public init(
            network: ConfigImage.Build.Network? = nil
        ) {
            self.network = network
        }

        /// mode and allow as for runs. Defaults add the OS archive and the hosts of runtimes and
        /// tools.
        ///
        /// Schema: defs-v1.schema.json#/$defs/image/properties/build/properties/network.
        public struct Network: Codable, Sendable, Equatable, Hashable {
            public var allow: [ConfigRule]?
            public var mode: ConfigNetworkMode?

            public init(
                allow: [ConfigRule]? = nil,
                mode: ConfigNetworkMode? = nil
            ) {
                self.allow = allow
                self.mode = mode
            }
        }
    }

    /// Linux only.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/distro.
    public enum Distro: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case ubuntu2404 = "ubuntu-24.04"
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/files/items.
    public struct FilesItem: Codable, Sendable, Equatable, Hashable {
        public var from: String?
        public var mode: String?
        public var to: String?

        public init(
            from: String? = nil,
            mode: String? = nil,
            to: String? = nil
        ) {
            self.from = from
            self.mode = mode
            self.to = to
        }
    }

    /// Package names, optionally name=version.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/packages.
    public struct Packages: Codable, Sendable, Equatable, Hashable {
        public var apt: [String]?
        public var brew: [String]?

        public init(
            apt: [String]? = nil,
            brew: [String]? = nil
        ) {
            self.apt = apt
            self.brew = brew
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/steps/items.
    public struct StepsItem: Codable, Sendable, Equatable, Hashable {
        public var name: String?
        public var run: String?
        /// Default 30 minutes (section 8.4).
        public var timeout: String?

        public init(
            name: String? = nil,
            run: String? = nil,
            timeout: String? = nil
        ) {
            self.name = name
            self.run = run
            self.timeout = timeout
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/tools/items.
    public struct ToolsItem: Codable, Sendable, Equatable, Hashable {
        public var install: String?
        public var name: String?
        public var sha256: String?
        public var url: String?

        public init(
            install: String? = nil,
            name: String? = nil,
            sha256: String? = nil,
            url: String? = nil
        ) {
            self.install = install
            self.name = name
            self.sha256 = sha256
            self.url = url
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/users/items.
    public struct UsersItem: Codable, Sendable, Equatable, Hashable {
        /// agent, root, or a name declared in image.users.
        public var name: String?
        public var sudo: Bool?
        public var uid: Int?

        public init(
            name: String? = nil,
            sudo: Bool? = nil,
            uid: Int? = nil
        ) {
            self.name = name
            self.sudo = sudo
            self.uid = uid
        }
    }
}

/// The way each MCP server of the Mac reaches a run (amendment C71).
///
/// Schema: defs-v1.schema.json#/$defs/mcp.
public struct ConfigMcp: Codable, Sendable, Equatable, Hashable {
    /// One entry per MCP server name of the project's .mcp.json or of the agent's own config on the
    /// Mac, at most 32. A server not listed is off. A Project file's entry overrides the Global
    /// entry key by key (amendment C71).
    public var servers: [String: ConfigMcp.ServersEntry]?

    public init(
        servers: [String: ConfigMcp.ServersEntry]? = nil
    ) {
        self.servers = servers
    }

    /// Schema: defs-v1.schema.json#/$defs/mcp/properties/servers/additionalProperties.
    public struct ServersEntry: Codable, Sendable, Equatable, Hashable {
        /// The hosts the server reaches, at most 32. In way copy or connect they become rules of
        /// the run.
        public var hosts: [String]?
        /// off: the server stays on the Mac. copy: its entry goes into the VM and runs there.
        /// connect: the VM connects to the server, through the gateway (amendment C71).
        public var way: ConfigMcpWay?

        public init(
            hosts: [String]? = nil,
            way: ConfigMcpWay? = nil
        ) {
            self.hosts = hosts
            self.way = way
        }
    }
}

/// off: the server stays on the Mac. copy: its entry goes into the VM and runs there. connect: the
/// VM connects to the server, through the gateway (amendment C71).
///
/// Schema: defs-v1.schema.json#/$defs/mcpWay.
public enum ConfigMcpWay: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case off
    case copy
    case connect
}

/// Schema: defs-v1.schema.json#/$defs/networkMode.
public enum ConfigNetworkMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case allowlist
    case open
    case blocked
    case agentMcp = "agent-mcp"
}

/// A Project file, ~/.aviary/projects/<project-id>/config.yaml. Its run section and every
/// agents.<agent-id>.run section are the Project level (P) of 13.3; image keys are build settings.
///
/// Schema: config-project-v1.schema.json#.
public struct ConfigProject: Codable, Sendable, Equatable, Hashable {
    /// One entry per agent id: the Project level for that agent only (13.3 level 5), with the run
    /// keys the Project level may set. Version 1 refuses this section (amendment B13).
    public var agents: [String: ConfigProject.AgentsEntry]?
    /// The auto level of each advice domain (context plan section 10 B). The highest level that
    /// sets a key wins.
    public var auto: ConfigAuto?
    /// Build settings, set only in a Project or BaseImage file.
    public var image: ConfigImage?
    public var kind: String?
    /// The way each MCP server of the Mac reaches a run (amendment C71).
    public var mcp: ConfigMcp?
    /// Spec is silent on which project keys are required; all three are, because the examples of
    /// 13.5 set all three and the project is found by its path.
    public var project: ConfigProject.Project?
    /// The run section shared by every kind. Each key carries the levels of 13.4 that may set it; a
    /// key set at another level is refused after the schema pass.
    public var run: ConfigRun?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?

    public init(
        agents: [String: ConfigProject.AgentsEntry]? = nil,
        auto: ConfigAuto? = nil,
        image: ConfigImage? = nil,
        kind: String? = nil,
        mcp: ConfigMcp? = nil,
        project: ConfigProject.Project? = nil,
        run: ConfigRun? = nil,
        schema: Int? = nil
    ) {
        self.agents = agents
        self.auto = auto
        self.image = image
        self.kind = kind
        self.mcp = mcp
        self.project = project
        self.run = run
        self.schema = schema
    }

    /// Schema: config-project-v1.schema.json#/properties/agents/additionalProperties.
    public struct AgentsEntry: Codable, Sendable, Equatable, Hashable {
        /// The run section shared by every kind. Each key carries the levels of 13.4 that may set
        /// it; a key set at another level is refused after the schema pass.
        public var run: ConfigRun?

        public init(
            run: ConfigRun? = nil
        ) {
            self.run = run
        }
    }

    /// Spec is silent on which project keys are required; all three are, because the examples of
    /// 13.5 set all three and the project is found by its path.
    ///
    /// Schema: config-project-v1.schema.json#/properties/project.
    public struct Project: Codable, Sendable, Equatable, Hashable {
        /// The folder name plus 6 hex characters of a hash of its path at creation, such as
        /// payments-api-3f9a2c. Spec is silent: the folder name's character set and the case of the
        /// hex digits; lowercase hex is read from the examples. The hash itself is open question
        /// Q13.
        public var id: String?
        public var name: String?
        /// The project's folder on the Mac; the project is found by this path (TODO-10 for moved
        /// folders). Whether it exists and is a folder 9.13 allows is checked in the meaning pass.
        public var path: String?

        public init(
            id: String? = nil,
            name: String? = nil,
            path: String? = nil
        ) {
            self.id = id
            self.name = name
            self.path = path
        }
    }
}

/// Schema: rule.schema.json#.
public struct ConfigRule: Codable, Sendable, Equatable, Hashable {
    /// A credential slot, or absent.
    public var credential: String?
    /// An exact host name, or *.example.com for every subdomain of example.com but not example.com
    /// itself.
    public var host: String?
    /// Rule ids, credential slot names and request schema names.
    public var id: String?
    /// 1 MiB unless the rule says otherwise.
    public var maxRequestBytes: Int?
    public var methods: [String]?
    public var name: String?
    public var paths: [String]?
    public var port: Int?
    /// http is HTTP or HTTPS; tcp is an opaque stream to one host and port and can't carry a
    /// credential.
    public var `protocol`: ConfigRule.ProtocolValue?
    /// A request schema the body must match (section 7.9).
    public var schema: String?
    public var websocket: Bool?

    public init(
        credential: String? = nil,
        host: String? = nil,
        id: String? = nil,
        maxRequestBytes: Int? = nil,
        methods: [String]? = nil,
        name: String? = nil,
        paths: [String]? = nil,
        port: Int? = nil,
        `protocol`: ConfigRule.ProtocolValue? = nil,
        schema: String? = nil,
        websocket: Bool? = nil
    ) {
        self.credential = credential
        self.host = host
        self.id = id
        self.maxRequestBytes = maxRequestBytes
        self.methods = methods
        self.name = name
        self.paths = paths
        self.port = port
        self.protocol = `protocol`
        self.schema = schema
        self.websocket = websocket
    }

    /// http is HTTP or HTTPS; tcp is an opaque stream to one host and port and can't carry a
    /// credential.
    ///
    /// Schema: rule.schema.json#/properties/protocol.
    public enum ProtocolValue: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case http
        case tcp
    }
}

/// The run section shared by every kind. Each key carries the levels of 13.4 that may set it; a key
/// set at another level is refused after the schema pass.
///
/// Schema: defs-v1.schema.json#/$defs/run.
public struct ConfigRun: Codable, Sendable, Equatable, Hashable {
    public var agent: ConfigRun.Agent?
    public var changes: ConfigRun.Changes?
    public var context: ConfigRun.Context?
    /// Merged; never secrets, which belong in credential slots.
    public var env: [String: String]?
    public var filesystem: ConfigRun.Filesystem?
    public var guest: ConfigRun.Guest?
    public var image: ConfigRun.Image?
    public var network: ConfigRun.Network?
    /// Ports of the VM forwarded to 127.0.0.1 and ::1 of the Mac, at most 16, each Mac port at or
    /// above 1024 and listed once. The Run level's list replaces the Project's list (amendment
    /// C41).
    public var ports: [String]?
    /// Expands to the four dimensions (section 7.3).
    public var profile: ConfigSecurityProfile?
    public var security: ConfigRun.Security?
    public var vm: ConfigRun.Vm?

    public init(
        agent: ConfigRun.Agent? = nil,
        changes: ConfigRun.Changes? = nil,
        context: ConfigRun.Context? = nil,
        env: [String: String]? = nil,
        filesystem: ConfigRun.Filesystem? = nil,
        guest: ConfigRun.Guest? = nil,
        image: ConfigRun.Image? = nil,
        network: ConfigRun.Network? = nil,
        ports: [String]? = nil,
        profile: ConfigSecurityProfile? = nil,
        security: ConfigRun.Security? = nil,
        vm: ConfigRun.Vm? = nil
    ) {
        self.agent = agent
        self.changes = changes
        self.context = context
        self.env = env
        self.filesystem = filesystem
        self.guest = guest
        self.image = image
        self.network = network
        self.ports = ports
        self.profile = profile
        self.security = security
        self.vm = vm
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/agent.
    public struct Agent: Codable, Sendable, Equatable, Hashable {
        /// Added before the user's own arguments.
        public var args: [String]?
        /// The agent's effort level, one of the agent definition's effortLevels; passed through its
        /// effortArgs.
        public var effort: String?
        /// The hook set of the agent's definition (context.hookSets) that Aviary adds to the run,
        /// or none. Not set: none. The guest runs it as the agent's managed hooks (stage 3, ruling
        /// S4).
        public var hookSet: String?
        /// Section 12.1.
        public var importSettings: Bool?
        public var mcp: ConfigRun.Agent.Mcp?
        /// The agent's model, passed through the agent definition's modelArgs. Letters, digits,
        /// '.', '-', '_', '[', ']'; at most 64 characters; not starting with '-'. auto: Aviary
        /// picks one of the definition's models at start and keeps it for the run; refused for an
        /// agent whose definition lists no models (amendment C69).
        public var model: String?
        /// The sign-in way of the run's agent: the id of a way in the credentials block of the
        /// agent's definition. Not set: the only way that has a stored credential, or the first in
        /// the definition's order when several have one (wave 14, rulings N6 and N7).
        public var signIn: String?
        /// Section 12.1.
        public var skipPermissions: Bool?

        public init(
            args: [String]? = nil,
            effort: String? = nil,
            hookSet: String? = nil,
            importSettings: Bool? = nil,
            mcp: ConfigRun.Agent.Mcp? = nil,
            model: String? = nil,
            signIn: String? = nil,
            skipPermissions: Bool? = nil
        ) {
            self.args = args
            self.effort = effort
            self.hookSet = hookSet
            self.importSettings = importSettings
            self.mcp = mcp
            self.model = model
            self.signIn = signIn
            self.skipPermissions = skipPermissions
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/agent/properties/mcp.
        public struct Mcp: Codable, Sendable, Equatable, Hashable {
            /// The MCP servers of the project's .mcp.json the agent may load, at most 32. Not set:
            /// Aviary adds nothing and the agent loads what it has. An empty list: no MCP server at
            /// all. The Run level's list replaces the Project's list (amendment C46).
            public var allow: [String]?

            public init(
                allow: [String]? = nil
            ) {
                self.allow = allow
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/changes.
    public struct Changes: Codable, Sendable, Equatable, Hashable {
        /// Isolated workspace only.
        public var apply: ConfigChangeApply?
        /// Section 9.9.
        public var limits: ConfigRun.Changes.Limits?
        public var openReviewWindow: Bool?
        /// Union, added to the section 9.7 defaults.
        public var protected: [String]?
        public var protectedDefaults: Bool?
        /// turn-end is reserved and refused in version 1.
        public var review: ConfigChangeReview?

        public init(
            apply: ConfigChangeApply? = nil,
            limits: ConfigRun.Changes.Limits? = nil,
            openReviewWindow: Bool? = nil,
            protected: [String]? = nil,
            protectedDefaults: Bool? = nil,
            review: ConfigChangeReview? = nil
        ) {
            self.apply = apply
            self.limits = limits
            self.openReviewWindow = openReviewWindow
            self.protected = protected
            self.protectedDefaults = protectedDefaults
            self.review = review
        }

        /// Section 9.9.
        ///
        /// Schema: defs-v1.schema.json#/$defs/run/properties/changes/properties/limits.
        public struct Limits: Codable, Sendable, Equatable, Hashable {
            /// Binary units: 1 MB is 1024 * 1024 bytes, 1 GB is 1024 MB. Units are case-sensitive;
            /// one optional space before the unit.
            public var maxBytes: String?
            public var maxDeletionPercent: Int?
            public var maxDeletions: Int?
            public var maxFiles: Int?

            public init(
                maxBytes: String? = nil,
                maxDeletionPercent: Int? = nil,
                maxDeletions: Int? = nil,
                maxFiles: Int? = nil
            ) {
                self.maxBytes = maxBytes
                self.maxDeletionPercent = maxDeletionPercent
                self.maxDeletions = maxDeletions
                self.maxFiles = maxFiles
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/context.
    public struct Context: Codable, Sendable, Equatable, Hashable {
        /// The percent of the context window at which Aviary acts as run.context.atAct says. Above
        /// run.context.warnAt after the fold (amendment C45).
        public var actAt: Int?
        /// What Aviary does at run.context.actAt: notify shows it; compact types the agent's
        /// compact command at the end of its turn; pause puts the run on standby (amendments C45
        /// and C47).
        public var atAct: ConfigRun.Context.AtAct?
        /// The agent's context window in tokens, or auto for the agent's own choice. It reaches the
        /// agent as the launch argument its definition names; an agent whose definition names none
        /// has no such control (amendment C45).
        public var size: String?
        /// The percent of the context window at which Aviary warns. Below run.context.actAt
        /// (amendment C45).
        public var warnAt: Int?

        public init(
            actAt: Int? = nil,
            atAct: ConfigRun.Context.AtAct? = nil,
            size: String? = nil,
            warnAt: Int? = nil
        ) {
            self.actAt = actAt
            self.atAct = atAct
            self.size = size
            self.warnAt = warnAt
        }

        /// What Aviary does at run.context.actAt: notify shows it; compact types the agent's
        /// compact command at the end of its turn; pause puts the run on standby (amendments C45
        /// and C47).
        ///
        /// Schema: defs-v1.schema.json#/$defs/run/properties/context/properties/atAct.
        public enum AtAct: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case notify
            case compact
            case pause
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem.
    public struct Filesystem: Codable, Sendable, Equatable, Hashable {
        public var direct: ConfigRun.Filesystem.Direct?
        public var mode: ConfigFilesystemMode?
        /// Replaces the list of section 9.4.
        public var vmLocal: [String]?
        /// Further folders of the Mac, cloned into the run and read-only in the VM at the same
        /// path. At most 8, each listed once; no folder may be or lie under another. The Run
        /// level's list replaces the Project's list.
        public var volumes: [String]?

        public init(
            direct: ConfigRun.Filesystem.Direct? = nil,
            mode: ConfigFilesystemMode? = nil,
            vmLocal: [String]? = nil,
            volumes: [String]? = nil
        ) {
            self.direct = direct
            self.mode = mode
            self.vmLocal = vmLocal
            self.volumes = volumes
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem/properties/direct.
        public struct Direct: Codable, Sendable, Equatable, Hashable {
            /// Start snapshot, section 9.12.
            public var snapshot: Bool?

            public init(
                snapshot: Bool? = nil
            ) {
                self.snapshot = snapshot
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/guest.
    public struct Guest: Codable, Sendable, Equatable, Hashable {
        /// Linux only for values other than agent (OD-3).
        public var user: String?

        public init(
            user: String? = nil
        ) {
            self.user = user
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/image.
    public struct Image: Codable, Sendable, Equatable, Hashable {
        /// Pins a retained Ready version (--image v3).
        public var version: Int?

        public init(
            version: Int? = nil
        ) {
            self.version = version
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/network.
    public struct Network: Codable, Sendable, Equatable, Hashable {
        /// Union across levels; Run adds with --allow host[:port].
        public var allow: [ConfigRule]?
        /// Union; CIDR ranges within the private ranges of 10.4.
        public var allowPrivate: [String]?
        /// Union; IPv4 or IPv6 addresses and ranges a run may not reach, at most 256. It only
        /// blocks; it never opens an address (amendment C42).
        public var blockAddresses: [String]?
        /// The countries whose addresses a run may not reach, at most 250. The highest level that
        /// sets the list wins, so an empty list lifts the default (amendment C42).
        public var blockCountries: [String]?
        /// Union; applies in both modes.
        public var deny: [String]?
        /// Union; lists allow-rule ids to drop; can't drop the agent definition's own rules.
        public var disable: [String]?
        public var mode: ConfigNetworkMode?
        /// Open mode only.
        public var quic: Bool?
        /// Metadata is always recorded.
        public var recordBodies: Bool?
        public var registry: ConfigRun.Network.Registry?
        /// Union; the hosts whose TLS av-proxy does not end, port 443 only. In allowlist mode the
        /// host must also be allowed; deny and the firewall win (amendment C43).
        public var tlsPassthrough: [String]?

        public init(
            allow: [ConfigRule]? = nil,
            allowPrivate: [String]? = nil,
            blockAddresses: [String]? = nil,
            blockCountries: [String]? = nil,
            deny: [String]? = nil,
            disable: [String]? = nil,
            mode: ConfigNetworkMode? = nil,
            quic: Bool? = nil,
            recordBodies: Bool? = nil,
            registry: ConfigRun.Network.Registry? = nil,
            tlsPassthrough: [String]? = nil
        ) {
            self.allow = allow
            self.allowPrivate = allowPrivate
            self.blockAddresses = blockAddresses
            self.blockCountries = blockCountries
            self.deny = deny
            self.disable = disable
            self.mode = mode
            self.quic = quic
            self.recordBodies = recordBodies
            self.registry = registry
            self.tlsPassthrough = tlsPassthrough
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/registry.
        public struct Registry: Codable, Sendable, Equatable, Hashable {
            /// Section 10.9.
            public var cooldownDays: Int?
            /// Section 10.9.
            public var installScripts: Bool?

            public init(
                cooldownDays: Int? = nil,
                installScripts: Bool? = nil
            ) {
                self.cooldownDays = cooldownDays
                self.installScripts = installScripts
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/security.
    public struct Security: Codable, Sendable, Equatable, Hashable {
        /// Union, added to the built-in list of section 9.11.
        public var exclude: [String]?

        public init(
            exclude: [String]? = nil
        ) {
            self.exclude = exclude
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/vm.
    public struct Vm: Codable, Sendable, Equatable, Hashable {
        /// Overrides the profile's value.
        public var cpus: Int?
        /// Overrides the profile's value.
        public var memory: String?
        /// A name in vm.profiles.
        public var profile: String?

        public init(
            cpus: Int? = nil,
            memory: String? = nil,
            profile: String? = nil
        ) {
            self.cpus = cpus
            self.memory = memory
            self.profile = profile
        }
    }
}

/// Schema: defs-v1.schema.json#/$defs/securityProfile.
public enum ConfigSecurityProfile: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case strict
    case openNetwork = "open-network"
    case direct
    case fullAccess = "full-access"
}

// MARK: - Key table

/// Every key path of each configuration kind, read from the schemas: the one place a key is defined
/// (spec 15.7). `*` stands for any key of a map.
public enum ConfigKeyTable {
    /// The key paths of a kind, sorted.
    public static func keys(for kind: ConfigKind) -> [ConfigKeyInfo] {
        switch kind {
        case .agent: return agent
        case .baseImage: return baseImage
        case .global: return global
        case .project: return project
        }
    }

    /// The keys of the Agent kind (config-agent-v1.schema.json).
    public static let agent: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "baseImage", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "baseImage.version",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "definition", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "id", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run.agent", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end"
        ),
        ConfigKeyInfo(
            path: "run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.actAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 90,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.atAct",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "notify",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.size",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "auto",
            hint: "write auto, or 100000 to 1000000 tokens in quotes, such as \"200000\""
        ),
        ConfigKeyInfo(
            path: "run.context.warnAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 70,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(path: "run.guest", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users"
        ),
        ConfigKeyInfo(path: "run.image", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\""
        ),
        ConfigKeyInfo(
            path: "run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "strict",
            hint: "use strict or open-network"
        ),
        ConfigKeyInfo(
            path: "run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "run.vm", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large"
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
    ]

    /// The keys of the BaseImage kind (config-baseimage-v1.schema.json).
    public static let baseImage: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "agents", keyClass: .image, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "env",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "files",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "from",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: "write a base definition name such as ubuntu-24.04"
        ),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "name",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "use lowercase letters, digits, dots, hyphens and underscores"
        ),
        ConfigKeyInfo(path: "os", keyClass: .image, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "packages",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "packages.apt",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "packages.brew",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "runtimes",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "steps",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "tools",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "users",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
    ]

    /// The keys of the Global kind (config-global-v1.schema.json).
    public static let global: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "advanced", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "advanced.keepVM",
            keyClass: nil,
            levels: [.global],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "advanced.logLevel",
            keyClass: nil,
            levels: [.global],
            defaultValue: "info",
            hint: nil
        ),
        ConfigKeyInfo(path: "agents", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "agents.*.enabled",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(path: "app", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "app.banner",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "app.launchAtLogin",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "app.menuBarIcon",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "app.terminalApp",
            keyClass: nil,
            levels: [.global],
            defaultValue: "terminal",
            hint: "use terminal or iterm2"
        ),
        ConfigKeyInfo(path: "auto", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "auto.context",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "off",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "auto.memory",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "off",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "auto.model",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "off",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "auto.provider",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "rules",
            hint: nil
        ),
        ConfigKeyInfo(path: "images", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "images.autoRebuild",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "images.concurrentBuilds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "images.keepVersions",
            keyClass: nil,
            levels: [.global],
            defaultValue: 2,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "images.maxAgeDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 14,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "integrations",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "integrations.otlpEndpoint",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "mcp", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "mcp.servers",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.hosts",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.way",
            keyClass: nil,
            levels: [],
            defaultValue: "off",
            hint: "use off, copy or connect"
        ),
        ConfigKeyInfo(path: "run", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run.agent", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end"
        ),
        ConfigKeyInfo(
            path: "run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.actAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 90,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.atAct",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "notify",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.size",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "auto",
            hint: "write auto, or 100000 to 1000000 tokens in quotes, such as \"200000\""
        ),
        ConfigKeyInfo(
            path: "run.context.warnAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 70,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(path: "run.guest", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users"
        ),
        ConfigKeyInfo(path: "run.image", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\""
        ),
        ConfigKeyInfo(
            path: "run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "strict",
            hint: "use strict or open-network"
        ),
        ConfigKeyInfo(
            path: "run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "run.vm", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large"
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "security", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "security.canaries",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "security.pauseOnCanary",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "security.terminalFilter",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(path: "storage", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "storage.bodyRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "storage.keepRunsDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "storage.root",
            keyClass: nil,
            levels: [.global],
            defaultValue: "~/Library/Application Support/Aviary",
            hint: "write an absolute path, or one that starts with ~/"
        ),
        ConfigKeyInfo(
            path: "storage.undoRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "storage.workspaceRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 7,
            hint: nil
        ),
        ConfigKeyInfo(path: "vm", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "vm.memoryBudgetPercent",
            keyClass: nil,
            levels: [.global],
            defaultValue: 75,
            hint: "use a value from 25 to 90"
        ),
        ConfigKeyInfo(
            path: "vm.profiles",
            keyClass: nil,
            levels: [.global],
            defaultValue: [
                "large": ["cpus": 8, "memory": "24GB"],
                "small": ["cpus": 2, "memory": "4GB"],
                "standard": ["cpus": 4, "memory": "12GB"],
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "vm.profiles.*.cpus",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "vm.profiles.*.memory",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(path: "vm.warm", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "vm.warm.linux",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "vm.warm.macos",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil
        ),
    ]

    /// The keys of the Project kind (config-project-v1.schema.json).
    public static let project: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "agents", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "agents.*.run",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end"
        ),
        ConfigKeyInfo(
            path: "agents.*.run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.context.actAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 90,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.context.atAct",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "notify",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.context.size",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "auto",
            hint: "write auto, or 100000 to 1000000 tokens in quotes, such as \"200000\""
        ),
        ConfigKeyInfo(
            path: "agents.*.run.context.warnAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 70,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.guest",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users"
        ),
        ConfigKeyInfo(
            path: "agents.*.run.image",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\""
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "strict",
            hint: "use strict or open-network"
        ),
        ConfigKeyInfo(
            path: "agents.*.run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large"
        ),
        ConfigKeyInfo(path: "auto", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "auto.context",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "off",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "auto.memory",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "off",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "auto.model",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "off",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "auto.provider",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: "rules",
            hint: nil
        ),
        ConfigKeyInfo(path: "image", keyClass: .image, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "image.arch",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.base",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.build",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.build.network",
            keyClass: .image,
            levels: [.project],
            defaultValue: ["mode": "allowlist"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.build.network.allow",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.build.network.mode",
            keyClass: .image,
            levels: [],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\""
        ),
        ConfigKeyInfo(
            path: "image.disk",
            keyClass: .image,
            levels: [.project],
            defaultValue: "100GB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "image.distro",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.env",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.files",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.os",
            keyClass: .image,
            levels: [.project],
            defaultValue: "linux",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.packages",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.packages.apt",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.packages.brew",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.rosetta",
            keyClass: .image,
            levels: [.project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.runtimes",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.steps",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.tools",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.users",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.verify",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "mcp", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "mcp.servers",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.hosts",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.way",
            keyClass: nil,
            levels: [],
            defaultValue: "off",
            hint: "use off, copy or connect"
        ),
        ConfigKeyInfo(path: "project", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "project.id",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write the project id, such as payments-api-3f9a2c"
        ),
        ConfigKeyInfo(
            path: "project.name",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "project.path",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write the project folder's absolute path"
        ),
        ConfigKeyInfo(path: "run", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run.agent", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end"
        ),
        ConfigKeyInfo(
            path: "run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.actAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 90,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.atAct",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "notify",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.size",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "auto",
            hint: "write auto, or 100000 to 1000000 tokens in quotes, such as \"200000\""
        ),
        ConfigKeyInfo(
            path: "run.context.warnAt",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 70,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(path: "run.guest", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users"
        ),
        ConfigKeyInfo(path: "run.image", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\""
        ),
        ConfigKeyInfo(
            path: "run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "strict",
            hint: "use strict or open-network"
        ),
        ConfigKeyInfo(
            path: "run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "run.vm", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large"
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
    ]
}
