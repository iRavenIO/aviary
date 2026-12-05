import Foundation

// The run's Settings tab (rulings L1, L2, amendment C37). Protocol 16. `runSettings` answers
// the rows of one run; `setProjectSetting` saves one key of a fixed list in the run's project
// file. A saved value holds from the next start or Resume, never for a running run.
// Protocol 17 (M5 wave 13, rulings M1 to M4, M7): the keys of ports, the firewall and the
// bypass list, each list key with its own form check.
// Protocol 18 (amendment C45): the keys `run.context.*` and `auto.*`, and each row's limits.
// Protocol 20 (amendments C46, C47): the key `run.agent.mcp.allow`; `run.context.atAct`
// accepts `compact` and `pause`.
// Protocol 21 (wave 14, rulings N5 to N8): the key `run.agent.signIn`.

/// The level a value of the effective configuration came from (spec 13.3, 4.6). The level
/// `agents.<id>.run` of a project file shows as `project`.
public enum RunSettingLevel: String, Codable, Sendable, Equatable, CaseIterable {
    case `default`
    case global
    case agent
    case project
    case run
}

/// The keys the Settings tab shows, by their schema path, in the order of the rows.
public enum RunSettingKey: String, Codable, Sendable, Equatable, CaseIterable {
    case agentModel = "run.agent.model"
    case agentEffort = "run.agent.effort"
    /// The agent's permission setting. Shown here; saved through `setAgentPermissions`.
    case agentPermissions = "run.agent.skipPermissions"
    case vmProfile = "run.vm.profile"
    case vmCpus = "run.vm.cpus"
    case vmMemory = "run.vm.memory"
    case networkMode = "run.network.mode"
    case networkAllow = "run.network.allow"
    /// Blocked domains (wave 13 ruling M2). Protocol 17.
    case networkDeny = "run.network.deny"
    /// Blocked addresses and ranges (ruling M3). Protocol 17.
    case networkBlockAddresses = "run.network.blockAddresses"
    /// Blocked countries (ruling M4). An explicit empty list lifts the default `KP`.
    case networkBlockCountries = "run.network.blockCountries"
    /// Hosts that bypass the proxy (ruling M7). Protocol 17.
    case networkTLSPassthrough = "run.network.tlsPassthrough"
    case filesystemMode = "run.filesystem.mode"
    case filesystemVolumes = "run.filesystem.volumes"
    /// Ports forwarded from the VM to the Mac (ruling M1). Protocol 17.
    case ports = "run.ports"
    /// The image the run booted. Read only.
    case image = "run.image.version"
    /// The size at which the agent compacts: `auto` or a number of tokens (amendment C45).
    /// Protocol 18.
    case contextSize = "run.context.size"
    /// The percent of the window at which Aviary warns. Protocol 18.
    case contextWarnAt = "run.context.warnAt"
    /// The percent of the window at which Aviary acts; above `warnAt`. Protocol 18.
    case contextActAt = "run.context.actAt"
    /// What Aviary does at the act mark. Protocol 18.
    case contextAtAct = "run.context.atAct"
    /// Advice on the context: `off` or `suggest`. Protocol 18.
    case autoContext = "auto.context"
    /// Advice on memory: `off` or `suggest`. Protocol 18.
    case autoMemory = "auto.memory"
    /// Advice on the model: `off` or `suggest`. Protocol 18.
    case autoModel = "auto.model"
    /// Who gives the advice: `rules`. Protocol 18.
    case autoProvider = "auto.provider"
    /// The MCP servers of the project's `.mcp.json` the agent may load (amendment C46). Not
    /// set: no change; an empty list: no server. Protocol 20.
    case agentMcpAllow = "run.agent.mcp.allow"
    /// The sign-in way of the run's agent: the id of a way in its definition's credentials
    /// block (wave 14, rulings N6, N7). Not set: the only way with a stored credential, or the
    /// first in the definition's order. Protocol 21.
    case agentSignIn = "run.agent.signIn"
    /// The hook set of the agent's definition (`context.hookSets`) that Aviary adds to the
    /// run, or `none` (context plan, stage 3, rulings S2, S4). Levels G and P.
    case agentHookSet = "run.agent.hookSet"

    /// The keys `setProjectSetting` accepts (ruling L2): those the tab shows that have level P.
    public static let savable: [RunSettingKey] = [
        .agentModel, .agentEffort, .vmProfile, .vmCpus, .vmMemory, .networkMode, .networkDeny,
        .networkBlockAddresses, .networkBlockCountries, .networkTLSPassthrough,
        .filesystemVolumes, .ports, .contextSize, .contextWarnAt, .contextActAt, .contextAtAct,
        .autoContext, .autoMemory, .autoModel, .autoProvider, .agentMcpAllow, .agentSignIn,
        .agentHookSet,
    ]

    /// The list keys (`values`, not `value`).
    public static let lists: [RunSettingKey] = [
        .networkAllow, .networkDeny, .networkBlockAddresses, .networkBlockCountries,
        .networkTLSPassthrough, .filesystemVolumes, .ports, .agentMcpAllow,
    ]

    /// True for a key whose value is a list (`values`, not `value`).
    public var isList: Bool { Self.lists.contains(self) }

    /// True for a list key that `setProjectSetting` writes as an explicit empty list when it
    /// gets `values: []`, because an empty list at the project level differs from no value:
    /// `run.network.blockCountries` replaces the lower levels, so `[]` lifts the default `KP`
    /// (ruling M4). `run.agent.mcp.allow` keeps `[]` too: an empty list means no MCP server,
    /// while no value means no change (amendment C46). For every other list key `values: []`
    /// removes the key, as in protocol 16.
    public var keepsEmptyList: Bool { self == .networkBlockCountries || self == .agentMcpAllow }

    /// True when `setProjectSetting` accepts the key.
    public var isSavable: Bool { Self.savable.contains(self) }
}

/// `runSettings`: the settings of one run.
public struct RunSettingsRequest: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) { self.runId = runId }
}

/// One row of the Settings tab.
public struct RunSettingRow: Codable, Sendable, Equatable {
    /// The schema key, such as `run.vm.cpus` (`RunSettingKey`). A string, so a row of a newer
    /// daemon still decodes.
    public var key: String
    /// The value the run started with, as text; nil when it is not set. A list's items are
    /// joined with ", "; `values` holds them one by one.
    public var value: String?
    /// The items of a list key; nil for a scalar key.
    public var values: [String]?
    /// The level the run's value came from, from the run's stored record of origins.
    public var level: RunSettingLevel
    /// True when `setProjectSetting` accepts the key.
    public var savable: Bool
    /// The value the project file holds now, as text; nil when the file does not set it. It
    /// differs from `value` after a save: the saved value holds from the next start.
    public var projectValue: String?
    /// The items of a list key as the project file holds them now; nil when not set.
    public var projectValues: [String]?
    /// What the key accepts (protocol 18); nil for a key without fixed limits.
    public var limits: RunSettingLimits?

    public init(
        key: String, value: String? = nil, values: [String]? = nil,
        level: RunSettingLevel = .default, savable: Bool = false, projectValue: String? = nil,
        projectValues: [String]? = nil, limits: RunSettingLimits? = nil
    ) {
        self.limits = limits
        self.key = key
        self.value = value
        self.values = values
        self.level = level
        self.savable = savable
        self.projectValue = projectValue
        self.projectValues = projectValues
    }
}

/// What one key of the Settings tab accepts (protocol 18). A number lies in `minimum` to
/// `maximum`; a word is one of `choices`; a value in `unavailable` is in the schema but refused
/// in this version. The daemon enforces the same limits; the client may refuse early.
public struct RunSettingLimits: Codable, Sendable, Equatable {
    public var minimum: Int?
    public var maximum: Int?
    /// The words the key accepts besides a number, such as `auto`, or its whole list of values.
    public var choices: [String]?
    /// The values of `choices` refused in this version.
    public var unavailable: [String]?

    public init(
        minimum: Int? = nil, maximum: Int? = nil, choices: [String]? = nil,
        unavailable: [String]? = nil
    ) {
        self.minimum = minimum
        self.maximum = maximum
        self.choices = choices
        self.unavailable = unavailable
    }
}

/// The reply of `runSettings`: the rows in the order of `RunSettingKey.allCases`.
public struct RunSettingsReply: Codable, Sendable, Equatable {
    public var runId: String
    public var rows: [RunSettingRow]

    public init(runId: String, rows: [RunSettingRow]) {
        self.runId = runId
        self.rows = rows
    }
}

/// `setProjectSetting`: save one key in the run's project file. A scalar key takes `value`, a
/// list key (`RunSettingKey.isList`) takes `values`. A nil or empty value, or a nil list,
/// removes the key from the project file. An empty list removes it too, except for a key with
/// `keepsEmptyList` (`run.network.blockCountries`, `run.agent.mcp.allow`), where it is written
/// as `[]` (protocols 17 and 20).
public struct SetProjectSettingRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var key: String
    public var value: String?
    public var values: [String]?

    public init(runId: String, key: String, value: String? = nil, values: [String]? = nil) {
        self.runId = runId
        self.key = key
        self.value = value
        self.values = values
    }
}

/// The reply of `setProjectSetting`: what the project file holds now; both nil when the key
/// was removed.
public struct SetProjectSettingReply: Codable, Sendable, Equatable {
    public var runId: String
    public var key: String
    public var value: String?
    public var values: [String]?

    public init(runId: String, key: String, value: String? = nil, values: [String]? = nil) {
        self.runId = runId
        self.key = key
        self.value = value
        self.values = values
    }
}

/// The limits of `setProjectSetting` and of the run-level fields of `StartRunRequest` that
/// ruling L2 and L5 add. Both ends use them: the client to refuse early, the daemon to enforce.
public enum ProjectSettingLimits {
    /// The longest key, in bytes.
    public static let maxKeyBytes = 64
    /// The longest scalar value, in bytes. Spec is silent: far above any model, profile or size.
    public static let maxValueBytes = 256
    /// The most further folders (ruling L5).
    public static let maxVolumes = 8
    /// The longest folder path, in bytes (the schema's meaning check uses the same).
    public static let maxPathBytes = 1024
    /// The longest model or effort name a start request may carry, in bytes.
    public static let maxAgentValueBytes = 64
    /// The most entries of `run.ports` (ruling M1; the daemon's `PortChecks.maxCount`).
    public static let maxPorts = 16
    /// The most entries of `run.network.blockAddresses` (ruling M3;
    /// `FirewallChecks.maxAddresses`).
    public static let maxBlockAddresses = 256
    /// The most entries of `run.network.blockCountries` (ruling M4;
    /// `FirewallChecks.maxCountries`).
    public static let maxBlockCountries = 250
    /// The most entries of `run.network.deny` or `run.network.tlsPassthrough` one level may
    /// hold. Spec is silent: the schema sets no limit; this is the gateway's limit of deny
    /// entries (`GatewayWire.maxDenyEntries`), so a saved list never breaks a start.
    public static let maxHostPatterns = 1024
    /// The longest host pattern, in bytes (a DNS name; `GatewayWire.maxHostBytes`).
    public static let maxHostBytes = 253
    /// The longest entry of the ports, address or country lists, in bytes.
    public static let maxEntryBytes = 64
    /// `run.context.size` as a number of tokens (amendment C45; `ContextChecks` of the daemon).
    /// An agent's definition may narrow it with `context.sizeRange`.
    public static let contextSizeRange = 100_000...1_000_000
    /// The word of `run.context.size` that leaves the size to the agent.
    public static let contextSizeAuto = "auto"
    /// `run.context.warnAt`, percent of the window.
    public static let contextWarnAtRange = 50...95
    /// `run.context.actAt`, percent of the window; above `warnAt`.
    public static let contextActAtRange = 60...99
    /// The default of `run.context.warnAt`, percent (amendment C45).
    public static let contextWarnAtDefault = 70
    /// The default of `run.context.actAt`, percent (amendment C45).
    public static let contextActAtDefault = 90
    /// The values of `run.context.atAct`; `compact` and `pause` since amendment C47.
    public static let contextAtActValues = ["notify", "compact", "pause"]
    /// The most entries of `run.agent.mcp.allow` (amendment C46; the daemon's
    /// `McpChecks.maxCount`).
    public static let maxMcpServers = 32
    /// The longest MCP server name, in bytes (amendment C46; `McpChecks.maxNameBytes`).
    public static let maxMcpNameBytes = 64

    /// True when `name` is an MCP server name of amendment C46: 1 to `maxMcpNameBytes` bytes
    /// of ASCII letters, digits, `-` and `_`.
    public static func isMcpServerName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= maxMcpNameBytes else { return false }
        return bytes.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte) || byte == 0x2D || byte == 0x5F
        }
    }
    /// The values of `auto.context`, `auto.memory` and `auto.model`.
    public static let autoLevelValues = ["off", "suggest", "apply"]
    /// The values of `auto.provider`.
    public static let autoProviderValues = ["rules", "local-model"]

    /// True when `text` is a host pattern of the schema (`hostPattern`, spec 10.4): an exact
    /// host name, or `*.` and a host name, in ASCII letters, digits and `-`, labels of 1 to 63
    /// characters that neither start nor end with `-`.
    public static func isHostPatternForm(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= maxHostBytes else { return false }
        var name = Substring(text)
        if name.hasPrefix("*.") { name = name.dropFirst(2) }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            let scalars = label.unicodeScalars
            guard (1...63).contains(scalars.count), let first = scalars.first,
                let last = scalars.last, first != "-", last != "-"
            else { return false }
            return scalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-")
            }
        }
    }

    /// True when `text` holds a control character, a character that some YAML readers take
    /// for a line break, or a Unicode format character (general category Cf: the byte order
    /// mark, bidi embeddings, overrides, isolates and marks, zero-width space, soft hyphen,
    /// tags), which would make a path read differently from what it is (review L2).
    ///
    /// Spec is silent: the zero-width non-joiner (U+200C) and joiner (U+200D) pass. Persian
    /// and other scripts need them in ordinary words and file names, emoji sequences use the
    /// joiner, and neither reorders text the way a bidi control does.
    public static func hasControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
                || scalar == "\u{2028}" || scalar == "\u{2029}"
            {
                return true
            }
            if scalar == "\u{200C}" || scalar == "\u{200D}" { return false }
            return scalar.properties.generalCategory == .format
        }
    }

    /// True when `path` may be a further folder as far as its form goes: absolute, not `/`,
    /// within the length, with no control character. The daemon checks the rest.
    public static func isVolumeForm(_ path: String) -> Bool {
        path.hasPrefix("/") && path != "/" && path.utf8.count <= maxPathBytes && !hasControl(path)
    }
}
