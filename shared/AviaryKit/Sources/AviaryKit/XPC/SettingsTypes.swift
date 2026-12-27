import Foundation

// The run's Settings tab. Protocol 16. `runSettings` answers
// the rows of one run; `setProjectSetting` saves one key of a fixed list in the run's project
// file. A saved value holds from the next start or Resume, never for a running run.
// Protocol 17: the keys of ports, the firewall and the
// bypass list, each list key with its own form check.
// Protocol 18: each row's limits. Its keys `run.context.*` and `auto.*` are
// retired (`RunSettingKey.retiredKeys`).
// Protocol 20: the key `run.agent.mcp.allow`.
// Protocol 21: the key `run.agent.signIn`.

/// The level a value of the effective configuration came from. The level
/// `agents.<id>.run` of a project file shows as `project`.
public enum RunSettingLevel: String, Codable, Sendable, Equatable, CaseIterable {
    case `default`
    case global
    case agent
    case project
    case run
    /// The policy's default (protocol 52). An older build cannot decode it; the equal-protocol
    /// check keeps the two from talking.
    case policyDefault
    /// A value the policy forces (protocol 52).
    case policy

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RunSettingLevel(rawValue: raw) ?? .default
    }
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
    /// Blocked domains. Protocol 17.
    case networkDeny = "run.network.deny"
    /// Blocked addresses and ranges. Protocol 17.
    case networkBlockAddresses = "run.network.blockAddresses"
    /// Blocked countries. An explicit empty list lifts the default `KP`.
    case networkBlockCountries = "run.network.blockCountries"
    /// Hosts that bypass the proxy. Protocol 17.
    case networkTLSPassthrough = "run.network.tlsPassthrough"
    case filesystemMode = "run.filesystem.mode"
    case filesystemVolumes = "run.filesystem.volumes"
    /// Files changed on the Mac reach the workspace of an isolated run. A boolean, saved as `true` or `false`.
    case filesystemSyncFromMac = "run.filesystem.syncFromMac"
    /// Ports forwarded from the VM to the Mac. Protocol 17.
    case ports = "run.ports"
    /// The image the run booted. Read only.
    case image = "run.image.version"
    /// The MCP servers of the project's `.mcp.json` the agent may load. Not
    /// set: no change; an empty list: no server. Protocol 20.
    case agentMcpAllow = "run.agent.mcp.allow"
    /// The sign-in way of the run's agent: the id of a way in its definition's credentials
    /// block. Not set: the only way with a stored credential, or the
    /// first in the definition's order. Protocol 21.
    case agentSignIn = "run.agent.signIn"
    /// The hook set of the agent's definition (`context.hookSets`) that Aviary adds to the
    /// run, or `none`. Levels G and P.
    case agentHookSet = "run.agent.hookSet"
    /// Whether a Claude Code run gets Aviary's subagents and its work method, a boolean saved
    /// as `true` or `false`. Not set: true.
    case agentSubagents = "run.agent.subagents"
    /// How Aviary folds the finished turns of a conversation: `off`, `rules` or `model`. Not
    /// set: `off`. Levels G and P.
    case agentFold = "run.agent.fold"
    /// Output sifting. The row is savable only for an agent with Sift.
    case contextSift = "run.context.sift"
    /// Whether the run stays up until the person stops it, a boolean saved as `true` or
    /// `false`.
    case keepRunning = "run.keepRunning"
    /// When a kept run comes back. No effect without `run.keepRunning`.
    case restart = "run.restart"

    /// The keys `setProjectSetting` accepts: those the tab shows that have level P.
    public static let savable: [RunSettingKey] = [
        .agentModel, .agentEffort, .vmProfile, .vmCpus, .vmMemory, .networkMode, .networkDeny,
        .networkBlockAddresses, .networkBlockCountries, .networkTLSPassthrough,
        .filesystemVolumes, .filesystemSyncFromMac, .ports, .agentMcpAllow, .agentSignIn,
        .agentHookSet, .agentSubagents, .agentFold, .contextSift,
        .keepRunning, .restart,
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
    /// `run.network.blockCountries` replaces the lower levels, so `[]` lifts the default `KP`. `run.agent.mcp.allow` keeps `[]` too: an empty list means no MCP server,
    /// while no value means no change. For every other list key `values: []`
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
    /// True when a policy forces the key: no level may change it and `savable` is false. Absent from an older daemon, which reads as false.
    public var locked: Bool
    /// The id of the policy that forces, defaults or limits the key; nil when none does.
    public var policyId: String?
    /// The version of that policy.
    public var policyVersion: Int?

    public init(
        key: String, value: String? = nil, values: [String]? = nil,
        level: RunSettingLevel = .default, savable: Bool = false, projectValue: String? = nil,
        projectValues: [String]? = nil, limits: RunSettingLimits? = nil, locked: Bool = false,
        policyId: String? = nil, policyVersion: Int? = nil
    ) {
        self.limits = limits
        self.locked = locked
        self.policyId = policyId
        self.policyVersion = policyVersion
        self.key = key
        self.value = value
        self.values = values
        self.level = level
        self.savable = savable
        self.projectValue = projectValue
        self.projectValues = projectValues
    }

    // An older daemon sends none of the policy fields.
    public init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        key = try box.decode(String.self, forKey: .key)
        value = try box.decodeIfPresent(String.self, forKey: .value)
        values = try box.decodeIfPresent([String].self, forKey: .values)
        level = try box.decode(RunSettingLevel.self, forKey: .level)
        savable = try box.decode(Bool.self, forKey: .savable)
        projectValue = try box.decodeIfPresent(String.self, forKey: .projectValue)
        projectValues = try box.decodeIfPresent([String].self, forKey: .projectValues)
        limits = try box.decodeIfPresent(RunSettingLimits.self, forKey: .limits)
        locked = try box.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        policyId = try box.decodeIfPresent(String.self, forKey: .policyId)
        policyVersion = try box.decodeIfPresent(Int.self, forKey: .policyVersion)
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
/// add. Both ends use them: the client to refuse early, the daemon to enforce.
public enum ProjectSettingLimits {
    /// The longest key, in bytes.
    public static let maxKeyBytes = 64
    /// The longest scalar value, in bytes. Far above any model, profile or size.
    public static let maxValueBytes = 256
    /// The most further folders.
    public static let maxVolumes = 8
    /// The longest folder path, in bytes (the schema's meaning check uses the same).
    public static let maxPathBytes = 1024
    /// The longest model or effort name a start request may carry, in bytes.
    public static let maxAgentValueBytes = 64
    /// The most entries of `run.ports` (the daemon's `PortChecks.maxCount`).
    public static let maxPorts = 16
    /// The most entries of `run.network.blockAddresses` (`FirewallChecks.maxAddresses`).
    public static let maxBlockAddresses = 256
    /// The most entries of `run.network.blockCountries` (`FirewallChecks.maxCountries`).
    public static let maxBlockCountries = 250
    /// The most entries of `run.network.deny` or `run.network.tlsPassthrough` one level may
    /// hold. The schema sets no limit; this is the gateway's limit of deny
    /// entries (`GatewayWire.maxDenyEntries`), so a saved list never breaks a start.
    public static let maxHostPatterns = 1024
    /// The longest host pattern, in bytes (a DNS name; `GatewayWire.maxHostBytes`).
    public static let maxHostBytes = 253
    /// The longest entry of the ports, address or country lists, in bytes.
    public static let maxEntryBytes = 64
    /// The most entries of `run.agent.mcp.allow` (the daemon's
    /// `McpChecks.maxCount`).
    public static let maxMcpServers = 32
    /// The longest MCP server name, in bytes (`McpChecks.maxNameBytes`).
    public static let maxMcpNameBytes = 64

    /// True when `name` is an MCP server name: 1 to `maxMcpNameBytes` bytes
    /// of ASCII letters, digits, `-` and `_`.
    public static func isMcpServerName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= maxMcpNameBytes else { return false }
        return bytes.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte) || byte == 0x2D || byte == 0x5F
        }
    }

    /// True when `text` is a host pattern of the schema (`hostPattern`): an exact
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
    /// tags), which would make a path read differently from what it is.
    ///
    /// The zero-width non-joiner (U+200C) and joiner (U+200D) pass. Persian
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

// MARK: - configKeys

/// Where the value of a key in the "All settings" list comes from. A raw value of a newer
/// daemon that this build does not know decodes as `.default`.
public enum ConfigKeySource: String, Codable, Sendable, Equatable {
    case `default`
    case policyDefault
    case global
    case project
    case policy

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ConfigKeySource(rawValue: raw) ?? .default
    }
}

/// One key of class policy or preference, with its folded value.
public struct ConfigKeyRow: Codable, Sendable, Equatable {
    /// The dotted key path, such as `run.network.mode`.
    public var path: String
    public var title: String
    /// One name of `RunSettingGroupName`.
    public var group: String
    public var help: String
    /// The value as text; nil when nothing sets it. A list's items are joined with ", ".
    public var value: String?
    /// The items of a list key; nil for a scalar key.
    public var values: [String]?
    public var source: ConfigKeySource
    /// True when a policy forces the key.
    public var locked: Bool
    /// The policy that forces, defaults or limits the key; nil when none does.
    public var policyId: String?
    public var policyVersion: Int?
    /// What the policy's `allow` lets a lower level choose; nil when it names none.
    public var limits: RunSettingLimits?

    /// A policy leaves a person nothing to choose, so no control is shown for the key.
    public var isClosed: Bool {
        if locked { return true }
        if limits?.choices?.count == 1 { return true }
        return limits?.minimum != nil && limits?.minimum == limits?.maximum
    }

    public init(
        path: String, title: String, group: String, help: String, value: String? = nil,
        values: [String]? = nil, source: ConfigKeySource = .default, locked: Bool = false,
        policyId: String? = nil, policyVersion: Int? = nil, limits: RunSettingLimits? = nil
    ) {
        self.path = path
        self.title = title
        self.group = group
        self.help = help
        self.value = value
        self.values = values
        self.source = source
        self.locked = locked
        self.policyId = policyId
        self.policyVersion = policyVersion
        self.limits = limits
    }
}

/// The reply of `configKeys`: every key of class policy or preference, in the schema's order.
public struct ConfigKeysReply: Codable, Sendable, Equatable {
    public var rows: [ConfigKeyRow]
    /// Agents whose `agents.<id>.enabled` is false in the folded configuration. The New Run sheet leaves them out.
    public var disabledAgents: [String]?
    /// What the policy's `allow` lists for `run.agent.model` and `run.agent.effort`; nil when
    /// it names none. The New Run sheet keeps only these.
    public var allowedModels: [String]?
    public var allowedEfforts: [String]?

    public init(
        rows: [ConfigKeyRow], disabledAgents: [String]? = nil, allowedModels: [String]? = nil,
        allowedEfforts: [String]? = nil
    ) {
        self.rows = rows
        self.disabledAgents = disabledAgents
        self.allowedModels = allowedModels
        self.allowedEfforts = allowedEfforts
    }
}
