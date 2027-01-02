import AviaryKit

/// A configuration key that a policy closes: its value and who closed it. No control is shown for it.
public struct ClosedKey: Equatable, Sendable {
    public let value: String
    public let by: String

    public init(value: String, by: String) {
        self.value = value
        self.by = by
    }
}

/// The keys a policy closes, as the daemon's `configKeys` names them.
public struct ClosedKeys: Equatable, Sendable {
    public static let unnamedPolicy = "Set by a policy"
    private var keys: [String: ClosedKey] = [:]
    private var raw: [String: String] = [:]
    private var byPolicy: [String: Int] = [:]

    public init(_ reply: ConfigKeysReply? = nil) {
        for row in reply?.rows ?? [] where row.isClosed {
            let value =
                row.value ?? row.limits?.choices?.first ?? row.limits?.minimum.map(String.init)
            raw[row.path] = value
            keys[row.path] = ClosedKey(
                value: value.map { Self.words(row.path, $0) } ?? AllSettingsText.notSet,
                by: AllSettingsText.policy(row) ?? Self.unnamedPolicy)
            if let id = row.policyId { byPolicy[id, default: 0] += 1 }
        }
    }

    /// The value of a closed key as the configuration writes it.
    public func forced(_ path: String) -> String? { raw[path] }

    /// How many settings the policy of this id closes.
    public func count(policy id: String) -> Int { byPolicy[id] ?? 0 }

    /// The words the control of the key shows for this value when it is open.
    static func words(_ path: String, _ value: String) -> String {
        switch path {
        case RunSettingKey.networkMode.rawValue:
            NetworkMode(rawValue: value).map {
                SessionSettingsText.networkModeOption($0, agent: nil)
            } ?? value
        case RunSettingKey.filesystemMode.rawValue:
            FilesystemMode(rawValue: value).map(RunSettingsText.filesTitle) ?? value
        case NewRunChoice.Key.changes:
            ChangeApplyMode(rawValue: value).map(SessionSettingsText.changeApplyMode) ?? value
        case RunSettingKey.restart.rawValue:
            RestartRule(rawValue: value).map(KeepRunningText.rule) ?? value
        case RunSettingKey.keepRunning.rawValue:
            value == "true" ? "On" : value == "false" ? "Off" : value
        case RunSettingKey.agentPermissions.rawValue:
            value == "true"
                ? SessionSettingsText.agentPermissionMode(.skip)
                : value == "false" ? SessionSettingsText.agentPermissionMode(.ask) : value
        default: value
        }
    }

    /// A feature a company may close. Closed to off, its page or tab shows the words and who
    /// closed it; closed to on, its controls stay.
    public enum Feature: String, CaseIterable, Sendable {
        case browser, desktopSSH, memory, customImages, containers, contextFiles

        public var words: String {
            switch self {
            case .browser: "The browser is off."
            case .desktopSSH: "Claude Desktop over SSH is off."
            case .memory: "Shared memory is off."
            case .customImages: "Golden images are off."
            case .containers: "Containers are off."
            case .contextFiles: "Context files are off."
            }
        }
    }

    /// Set when a policy closes the feature to off: the words to show and who closed it.
    public func off(_ feature: Feature) -> ClosedKey? {
        guard let lock = keys["features." + feature.rawValue], lock.value == "false" else {
            return nil
        }
        return ClosedKey(value: feature.words, by: lock.by)
    }

    public subscript(_ path: String) -> ClosedKey? { keys[path] }
    public subscript(_ key: RunSettingKey) -> ClosedKey? { keys[key.rawValue] }
}

extension RunSettingRow {
    /// A policy leaves a person nothing to choose: forced, one choice only, or one number only.
    public var isClosed: Bool {
        if locked || limits?.choices?.count == 1 { return true }
        return limits?.minimum != nil && limits?.minimum == limits?.maximum
    }
}

extension NewRunChoice {
    /// The keys behind the rows of the New Run sheet.
    public enum Key {
        public static let network = RunSettingKey.networkMode.rawValue
        public static let allow = RunSettingKey.networkAllow.rawValue
        public static let files = RunSettingKey.filesystemMode.rawValue
        public static let model = RunSettingKey.agentModel.rawValue
        public static let effort = RunSettingKey.agentEffort.rawValue
        public static let guestUser = "run.guest.user"
        public static let changes = "run.changes.apply"
        public static let cpus = RunSettingKey.vmCpus.rawValue
        public static let memory = RunSettingKey.vmMemory.rawValue
        public static let keepRunning = RunSettingKey.keepRunning.rawValue
        public static let restart = RunSettingKey.restart.rawValue
        public static let profile = "run.profile"
    }

    /// The choice without anything for a closed key, so that a kept choice of an earlier run is not sent.
    public func without(_ closed: ClosedKeys) -> NewRunChoice {
        var out = self
        if closed[Key.network] != nil { out.networkMode = nil }
        if closed[Key.allow] != nil { out.allowText = "" }
        if closed[Key.files] != nil {
            out.filesystemMode = nil
            out.liveFolder = nil
        }
        if closed[Key.model] != nil { out.model = nil }
        if closed[Key.effort] != nil { out.effort = nil }
        if closed[Key.guestUser] != nil { out.guestUser = nil }
        if closed[Key.changes] != nil { out.changeApply = nil }
        if closed[Key.cpus] != nil { out.cpus = nil }
        if closed[Key.memory] != nil { out.memory = nil }
        if closed[Key.keepRunning] != nil { out.keepRunning = nil }
        if closed[Key.restart] != nil { out.restart = nil }
        if closed[Key.profile] != nil { out.profile = nil }
        return out
    }

    /// What a run of this choice gets: the policy's value for a closed key. Only for the warnings
    /// and the direct-share question, never sent.
    public func standing(under closed: ClosedKeys) -> NewRunChoice {
        var out = without(closed)
        out.filesystemMode =
            closed.forced(Key.files).flatMap(FilesystemMode.init) ?? out.filesystemMode
        out.networkMode = closed.forced(Key.network).flatMap(NetworkMode.init) ?? out.networkMode
        out.guestUser = closed.forced(Key.guestUser) ?? out.guestUser
        out.profile = closed.forced(Key.profile) ?? out.profile
        return out.onPlace
    }
}
