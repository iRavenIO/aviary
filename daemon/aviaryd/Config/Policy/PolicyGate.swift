import AviaryKit
import Foundation
import Synchronization

/// The policy a change to a run is checked against: a living run keeps
/// the policy it started with; for a run that does not live, the policy the daemon reads now.
public enum RunStartPolicy: Sendable, Equatable {
    /// The run has no living session: use the policy read now.
    case notLiving
    /// The run lives and started under this policy, or under none.
    case living(ActivePolicy?)

    /// The document to check against: the run's own, else `now()`.
    public func document(orNow now: () -> PolicyDocument?) -> PolicyDocument? {
        switch self {
        case .living(let policy): return policy?.document
        case .notLiving: return now()
        }
    }
}

/// Where the daemon asks for a living run's start policy. It is bound once the run coordinator
/// exists; until then every run reads as not living, so the policy read now applies.
public final class RunStartPolicies: Sendable {
    private let lookup = Mutex<(@Sendable (RunID) async -> RunStartPolicy)?>(nil)

    /// An unbound book.
    public init() {}

    /// Binds the lookup.
    public func bind(_ find: @escaping @Sendable (RunID) async -> RunStartPolicy) {
        lookup.withLock { $0 = find }
    }

    /// The start policy of `run`.
    public func policy(of run: RunID) async -> RunStartPolicy {
        guard let find = lookup.withLock({ $0 }) else { return .notLiving }
        return await find(run)
    }

    private let featureLookup = Mutex<(@Sendable (RunID) async -> FeatureSwitches?)?>(nil)

    /// Binds the lookup of a living run's feature switches.
    public func bindFeatures(_ find: @escaping @Sendable (RunID) async -> FeatureSwitches?) {
        featureLookup.withLock { $0 = find }
    }

    /// The feature switches of a living `run`, frozen at its start; nil when it does not live.
    public func features(of run: RunID) async -> FeatureSwitches? {
        guard let find = featureLookup.withLock({ $0 }) else { return nil }
        return await find(run)
    }
}

/// A feature a policy may turn off: `features.<name>`.
public enum PolicyFeature: String, Sendable, CaseIterable {
    case browser
    case containers
    case desktopSSH
    case memory
    case contextFiles
    case customImages

    /// `features.<name>`.
    public var path: KeyPath { KeyPath(keys: "features", rawValue) }

    /// The feature's name in a refusal.
    public var title: String {
        switch self {
        case .browser: "The agent browser"
        case .containers: "Containers"
        case .desktopSSH: "Claude Desktop over SSH"
        case .memory: "Memory"
        case .contextFiles: "Context files"
        case .customImages: "Custom images"
        }
    }
}

/// The feature switches of one effective configuration: the one way the daemon reads
/// `features.<name>`. A feature is on only when the
/// policy's `force` and `allow` leave it on and the folded value (defaults, the person's Global
/// value, the policy's `defaults` and `force`) is not `false`. A missing value reads as on, so
/// with no policy and no `features` key every feature is on, as before.
public struct FeatureSwitches: Sendable, Equatable {
    /// The policy the configuration was folded under, or nil.
    public let policy: PolicyDocument?
    /// The features whose folded value is `false`.
    public let offInSettings: Set<PolicyFeature>

    /// Every feature on: no policy and no `features` key.
    public static let allOn = FeatureSwitches(policy: nil, offInSettings: [])

    init(policy: PolicyDocument?, offInSettings: Set<PolicyFeature>) {
        self.policy = policy
        self.offInSettings = offInSettings
    }

    /// The switches of a folded tree.
    public init(tree: ConfigNode?, policy: PolicyDocument?) {
        self.init(
            policy: policy,
            offInSettings: Set(
                PolicyFeature.allCases.filter { tree?.node(at: $0.path)?.bool == false }))
    }

    /// The switches of a run's stored effective configuration (the `effectiveConfig` column).
    public init(effective: RecordJSON, policy: PolicyDocument?) {
        var off = Set<PolicyFeature>()
        if case .object(let root) = effective, case .object(let features)? = root["features"] {
            for feature in PolicyFeature.allCases
            where features[feature.rawValue] == .bool(false) {
                off.insert(feature)
            }
        }
        self.init(policy: policy, offInSettings: off)
    }

    /// True when `feature` is on.
    public func isOn(_ feature: PolicyFeature) -> Bool {
        !offInSettings.contains(feature) && PolicyGate.isOn(feature, under: policy)
    }

    /// The one check of a feature's call: refused when the feature is off, naming the
    /// policy when the policy turned it off, else the setting.
    public func check(_ feature: PolicyFeature) throws(AviaryError) {
        try PolicyGate.checkFeature(feature, under: policy)
        guard offInSettings.contains(feature) else { return }
        throw AviaryError(
            .invalidState,
            message: "\(feature.title) is turned off in the settings: \(feature.path) is false. "
                + "Set it to true in the Global settings to turn it on.")
    }
}

/// The one check every change.6 asks before it changes anything.
/// Each function is pure: it reads the policy and the proposed value and either returns or
/// throws an `AviaryError` that names the policy's id and version. With no policy every call
/// returns, so behaviour is exactly as without a policy.
public enum PolicyGate {
    /// `run.network.mode`.
    public static let networkModePath = KeyPath(keys: "run", "network", "mode")
    /// `run.network.allow`.
    public static let networkAllowPath = KeyPath(keys: "run", "network", "allow")
    /// `run.agent.skipPermissions`.
    public static let skipPermissionsPath = KeyPath(keys: "run", "agent", "skipPermissions")

    /// The path of `mcp.servers.<name>.way`.
    public static func mcpWayPath(_ name: String) -> KeyPath {
        KeyPath(keys: "mcp", "servers", name, "way")
    }

    /// Refuses every change while the policy file is not valid and no valid one was read before. Every check of a change asks this first.
    public static func checkReadable(_ policy: PolicyDocument?) throws(AviaryError) {
        if let policy, policy.isClosed { throw policy.closedRefusal }
    }

    /// Aviary never writes a policy. `target` is refused when it is either policy
    /// path, whether a policy is in force or not.
    public static func checkWriteTarget(_ target: String, policyPaths: [String?])
        throws(AviaryError)
    {
        // The Mac's volume ignores case and a folder may be a link, so
        // the paths are compared without case, and a file named like a policy file is refused
        // in any folder.
        let wanted = Set(Self.forms(of: target))
        let wantedName = (target as NSString).lastPathComponent.lowercased()
        for case let path? in policyPaths
        where !wanted.isDisjoint(with: Self.forms(of: path))
            || wantedName == (path as NSString).lastPathComponent.lowercased()
        {
            throw AviaryError(
                .invalidState,
                message: "\(path) is a policy file. Aviary never writes a policy; only its "
                    + "administrator can change it.")
        }
    }

    /// `path` as written and standardized, each without case. A path through a linked folder
    /// ends in the same file name, so the name check of `checkWriteTarget` refuses it.
    static func forms(of path: String) -> [String] {
        [path, (path as NSString).standardizingPath].map { $0.lowercased() }
    }

    /// Setting the key at `path` to `value` (nil removes it, which a policy never refuses: a
    /// forced value stays forced and an allowed set still applies to the levels below).
    public static func checkSet(
        _ path: KeyPath, to value: ConfigNode?, under policy: PolicyDocument?
    ) throws(AviaryError) {
        try checkReadable(policy)
        guard let policy, let value else { return }
        try inspect(value, at: path, policy)
    }

    /// The scalar `value` at `path`, as `checkSet` takes it.
    public static func checkSet(
        _ path: KeyPath, to value: ConfigNode.Value, under policy: PolicyDocument?
    ) throws(AviaryError) {
        try checkSet(path, to: ConfigNode(value, mark: requestMark), under: policy)
    }

    /// A whole configuration file as it would be saved: no forced key set to another value, no
    /// value outside the policy's `allow`.
    public static func checkFile(_ root: ConfigNode, under policy: PolicyDocument?)
        throws(AviaryError)
    {
        guard let policy else { return }
        try checkReadable(policy)
        try inspect(root, at: KeyPath(), policy)
        // An agent's run section folds as `run.*` (level 5), so it is
        // checked at that path too.
        for agent in root["agents"]?.entries ?? [] {
            if let run = agent.value["run"] {
                try inspect(run, at: KeyPath(keys: "run"), policy)
            }
        }
    }

    /// Adding one network rule for `host` to a run (`allowRule`, an access answer that adds a
    /// rule): refused when the policy forces the mode `blocked`, or when the host is outside
    /// the ceiling of `run.network.allow`.
    // Spec is silent on which forced modes refuse a new rule. A rule only lets traffic out, and
    // a policy that forces `blocked` wants none, so only that mode refuses one.
    public static func checkAddNetworkRule(host: String, under policy: PolicyDocument?)
        throws(AviaryError)
    {
        guard let policy else { return }
        try checkReadable(policy)
        if let forced = forcedValue(at: networkModePath, policy),
            forced.string == NetworkMode.blocked.rawValue
        {
            throw refusal(
                policy, key: networkModePath,
                reason: "forces the network mode blocked, so no rule can be added")
        }
        let entry = ConfigNode(
            .mapping([
                ConfigNode.Entry(
                    key: "host", keyMark: requestMark,
                    value: ConfigNode(.string(host), mark: requestMark))
            ]), mark: requestMark)
        try checkAddEntry(entry, toList: networkAllowPath, under: policy)
    }

    /// Removing the network rule `ruleId` from a run: refused when the policy forces an entry
    /// of `run.network.allow` with that id, which is always present.
    public static func checkRemoveNetworkRule(id ruleId: String, under policy: PolicyDocument?)
        throws(AviaryError)
    {
        try checkReadable(policy)
        guard let policy, let forced = policy.force.node(at: networkAllowPath)?.sequence else {
            return
        }
        if forced.contains(where: { $0["id"]?.string == ruleId }) {
            throw refusal(
                policy, key: networkAllowPath, reason: "forces this rule, so it cannot be removed")
        }
    }

    /// Adding `entry` to the list at `path`: refused when the policy's list there is the list
    /// (rule `replace`), or when the entry is outside the list's ceiling.
    public static func checkAddEntry(
        _ entry: ConfigNode, toList path: KeyPath, under policy: PolicyDocument?
    ) throws(AviaryError) {
        guard let policy else { return }
        try checkReadable(policy)
        if policy.force.node(at: path) != nil, !forcedListAdds(path) {
            throw refusal(policy, key: path, reason: "sets this list, so no entry can be added")
        }
        if let rule = policy.allowRule(for: path), case .patterns = rule.form,
            !rule.allowsEntry(entry)
        {
            throw refusal(policy, key: path, reason: "does not allow this entry (\(rule.summary))")
        }
    }

    // MARK: Features and access

    /// `access.kinds`.
    public static let accessKindsPath = KeyPath(keys: "access", "kinds")
    /// `access.answers`.
    public static let accessAnswersPath = KeyPath(keys: "access", "answers")

    /// True when `policy` leaves `feature` on. With no policy every feature is on. This is the
    /// policy's part only; `FeatureSwitches` adds the folded value (the person's own value and
    /// the policy's `defaults`), and every feature check goes through it.
    public static func isOn(_ feature: PolicyFeature, under policy: PolicyDocument?) -> Bool {
        guard let policy else { return true }
        if let forced = policy.force.node(at: feature.path), case .bool(let on) = forced.value,
            !on
        {
            return false
        }
        if let rule = policy.allowRule(for: feature.path),
            !rule.allows(ConfigNode(.bool(true), mark: requestMark))
        {
            return false
        }
        return true
    }

    /// The one check of a feature's call: refused, naming the policy, when the feature is
    /// off. With no policy it always returns.
    public static func checkFeature(_ feature: PolicyFeature, under policy: PolicyDocument?)
        throws(AviaryError)
    {
        guard let policy, !isOn(feature, under: policy) else { return }
        throw AviaryError(
            .invalidState,
            message: "\(feature.title) is turned off by "
                + "\(policy.label): \(feature.path). Only the policy's administrator can turn "
                + "it on.")
    }

    /// True when the agent may raise a request of `kind` (`access.kinds`): the kind is in the
    /// folded list of `effective` (the person's Global value, the policy's `defaults` and
    /// `force`; a missing list allows every kind) and the policy's `allow` patterns match it.
    public static func allowsAccessKind(
        _ kind: AccessRequestKind, effective: RecordJSON?, under policy: PolicyDocument?
    ) -> Bool {
        allowsListEntry(kind.rawValue, at: accessKindsPath, effective, policy)
    }

    /// The answers the dialog may offer (`access.answers`), read like `allowsAccessKind`;
    /// `deny` is always one. Nil when every answer is allowed.
    public static func allowedAnswers(effective: RecordJSON?, under policy: PolicyDocument?)
        -> [AccessAnswer]?
    {
        let allowed = AccessAnswer.allCases.filter {
            $0 == .deny || allowsListEntry($0.rawValue, at: accessAnswersPath, effective, policy)
        }
        return allowed.count == AccessAnswer.allCases.count ? nil : allowed
    }

    /// A value list of rule `replace`: `entry` must be in the folded
    /// list when there is one, and match the policy's `allow` patterns when it has them. A
    /// forced list reaches the folded list as it is, so it needs no case of its own here; only
    /// a stored configuration with no list at all falls back to it (fail closed).
    static func allowsListEntry(
        _ entry: String, at path: KeyPath, _ effective: RecordJSON?, _ policy: PolicyDocument?
    ) -> Bool {
        if policy?.isClosed == true { return false }
        let folded =
            list(at: path, in: effective)
            ?? policy?.force.node(at: path)?.sequence?.compactMap(\.string)
        if let folded, !folded.contains(entry) { return false }
        guard let policy else { return true }
        let node = ConfigNode(.string(entry), mark: requestMark)
        if let rule = policy.allowRule(for: path), !rule.allowsEntry(node) { return false }
        return true
    }

    /// The strings of the list at `path` in a stored configuration; nil when there is none.
    /// An entry that is not a string counts as no entry.
    static func list(at path: KeyPath, in effective: RecordJSON?) -> [String]? {
        var node = effective
        for case .key(let key) in path.components {
            guard case .object(let object)? = node else { return nil }
            node = object[key]
        }
        guard case .array(let items)? = node else { return nil }
        return items.compactMap {
            if case .string(let text) = $0 { return text }
            return nil
        }
    }

    // MARK: Steps

    /// The mark of a value that came from a request, not from a file.
    static let requestMark = SourceMark(file: "<request>", line: 1, column: 1)

    /// Checks `node`, written at `path`, against the force and the allow of `policy`, then each
    /// key of a mapping. The entries of a list are checked by the list's own rule, not one by one.
    static func inspect(_ node: ConfigNode, at path: KeyPath, _ policy: PolicyDocument)
        throws(AviaryError)
    {
        if let forced = forcedValue(at: path, policy) {
            switch (forced.value, node.value) {
            case (.mapping, .mapping):
                break
            case (.sequence, .sequence) where forcedListAdds(path):
                // Rules add and ceiling under force: the fold keeps the policy's entries
                // whatever this list holds.
                break
            default:
                if !same(forced, node) {
                    throw refusal(
                        policy, key: path,
                        reason: "forces this key to "
                            + PolicyAllowRule.text(forced))
                }
            }
        }
        if let rule = policy.allowRule(for: path) {
            switch rule.form {
            case .patterns:
                guard let items = node.sequence else {
                    throw refusal(
                        policy, key: path, reason: "does not allow this value (\(rule.summary))")
                }
                for (i, item) in items.enumerated() where !rule.allowsEntry(item) {
                    throw refusal(
                        policy, key: path.appending(index: i),
                        reason: "does not allow this entry (\(rule.summary))")
                }
            case .values, .range:
                if !rule.allows(node) {
                    throw refusal(
                        policy, key: path, reason: "does not allow this value (\(rule.summary))")
                }
            }
        }
        if let entries = node.entries {
            for entry in entries {
                try inspect(entry.value, at: path.appending(key: entry.key), policy)
            }
        }
    }

    /// The policy's forced value at `path`: the value written under `force`, else, for one of
    /// the four dimension keys, the value a forced `run.profile` expands to, held to the
    /// limit of the key, as the fold locks it.
    public static func forcedValue(at path: KeyPath, _ policy: PolicyDocument) -> ConfigNode? {
        if let literal = policy.force.node(at: path) { return literal }
        guard let name = policy.force.node(at: PrecedenceFold.profileKey)?.string,
            let profile = SecurityProfile(rawValue: name)
        else { return nil }
        guard let found = profile.expansion.first(where: { $0.key == path }) else { return nil }
        let value = ConfigNode(.string(found.value), mark: requestMark)
        if let rule = policy.allowRule(for: path), !rule.allows(value),
            let first = rule.firstAllowed
        {
            return first
        }
        return value
    }

    /// True when the policy's forced list at `path` adds to the lower levels' list (rule `add`,
    /// and rule `ceiling` under force), as the fold treats it.
    static func forcedListAdds(_ path: KeyPath) -> Bool {
        let merge = PolicyDocument.keyInfo(for: path)?.merge
        return merge == .add || merge == .ceiling
    }

    /// Equal values whatever their marks; numbers equal by value.
    static func same(_ a: ConfigNode, _ b: ConfigNode) -> Bool {
        if a.isEqualIgnoringMarks(to: b) { return true }
        if let x = a.double, let y = b.double { return x == y }
        return false
    }

    /// The refusal of a change: it names the policy's id and version and the key, never the
    /// value the request carried.
    static func refusal(_ policy: PolicyDocument, key: KeyPath, reason: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "\(policy.label.prefix(1).uppercased() + policy.label.dropFirst()) "
                + "\(reason): \(key). Nothing was changed; only the policy's administrator can "
                + "change the policy.")
    }
}
