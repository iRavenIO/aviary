import Foundation

// The run's Settings tab (rulings L1, L2, amendment C37). Protocol 16. `runSettings` answers
// the rows of one run; `setProjectSetting` saves one key of a fixed list in the run's project
// file. A saved value holds from the next start or Resume, never for a running run.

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
    case filesystemMode = "run.filesystem.mode"
    case filesystemVolumes = "run.filesystem.volumes"
    /// The image the run booted. Read only.
    case image = "run.image.version"

    /// The keys `setProjectSetting` accepts (ruling L2): those the tab shows that have level P.
    public static let savable: [RunSettingKey] = [
        .agentModel, .agentEffort, .vmProfile, .vmCpus, .vmMemory, .networkMode,
        .filesystemVolumes,
    ]

    /// True for a key whose value is a list (`values`, not `value`).
    public var isList: Bool { self == .networkAllow || self == .filesystemVolumes }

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

    public init(
        key: String, value: String? = nil, values: [String]? = nil,
        level: RunSettingLevel = .default, savable: Bool = false, projectValue: String? = nil,
        projectValues: [String]? = nil
    ) {
        self.key = key
        self.value = value
        self.values = values
        self.level = level
        self.savable = savable
        self.projectValue = projectValue
        self.projectValues = projectValues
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
/// list key (`run.filesystem.volumes`) takes `values`. A nil or empty value, or a nil or empty
/// list, removes the key from the project file.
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
