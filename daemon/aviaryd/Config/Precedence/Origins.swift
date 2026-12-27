/// What a policy's `allow` lets a lower level choose for one key, as
/// an origin shows it.
public enum AllowedValues: Sendable, Hashable, Codable {
    /// A set of values, each as its text.
    case values([String])
    /// A range of numbers; either bound may be absent.
    case range(min: Double?, max: Double?)
    /// The patterns every entry of a ceiling list must match.
    case patterns([String])
}

/// Where one value of the effective configuration was written.
public struct ValueOrigin: Sendable, Hashable, Codable {
    /// The level the value came from.
    public let level: ConfigLevel
    /// The file, line and column of the value. For a value set by expanding `run.profile`, the
    /// mark of that profile's value.
    public let mark: SourceMark
    /// The mark of the key that names the value; `nil` for list elements.
    public let keyMark: SourceMark?
    /// Set when the value came from expanding this profile at `level`.
    public let profile: SecurityProfile?
    /// True for a value the policy forces: no level may change it.
    public let locked: Bool
    /// For a key under the policy's `allow`, what a level may choose.
    public let allowed: AllowedValues?

    /// An origin. Without `locked`, a value of the policy's `force` level is locked and every
    /// other value is not.
    public init(
        level: ConfigLevel, mark: SourceMark, keyMark: SourceMark?, profile: SecurityProfile? = nil,
        locked: Bool? = nil, allowed: AllowedValues? = nil
    ) {
        self.level = level
        self.mark = mark
        self.keyMark = keyMark
        self.profile = profile
        self.locked = locked ?? (level == .policy)
        self.allowed = allowed
    }

    /// This origin with `allowed` set.
    public func with(allowed: AllowedValues?) -> ValueOrigin {
        ValueOrigin(
            level: level, mark: mark, keyMark: keyMark, profile: profile, locked: locked,
            allowed: allowed)
    }

    private enum CodingKeys: String, CodingKey {
        case level, mark, keyMark, profile, locked, allowed
    }

    /// Decodes an origin; `locked` and `allowed` may be absent (an origin written before the
    /// policy existed), which reads as not locked and no allowed set.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        level = try c.decode(ConfigLevel.self, forKey: .level)
        mark = try c.decode(SourceMark.self, forKey: .mark)
        keyMark = try c.decodeIfPresent(SourceMark.self, forKey: .keyMark)
        profile = try c.decodeIfPresent(SecurityProfile.self, forKey: .profile)
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        allowed = try c.decodeIfPresent(AllowedValues.self, forKey: .allowed)
    }

    /// Encodes an origin. `locked` is written only when true and `allowed` only when set, so
    /// an origin without a policy encodes as it did before the policy existed.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(level, forKey: .level)
        try c.encode(mark, forKey: .mark)
        try c.encodeIfPresent(keyMark, forKey: .keyMark)
        try c.encodeIfPresent(profile, forKey: .profile)
        if locked { try c.encode(true, forKey: .locked) }
        try c.encodeIfPresent(allowed, forKey: .allowed)
    }
}

/// A value an effective value replaced, with where it was written.
public struct OverriddenValue: Sendable, Equatable {
    /// Where the replaced value was written.
    public let origin: ValueOrigin
    /// The replaced value, with its own marks.
    public let value: ConfigNode

    /// A replaced value.
    public init(origin: ValueOrigin, value: ConfigNode) {
        self.origin = origin
        self.value = value
    }
}

/// The origin record of one key of the effective configuration: the level and mark it came
/// from, the values it overrode (oldest first) and, when another key's effective value takes
/// its effect away, why it is not applicable.
public struct KeyOrigin: Sendable, Equatable {
    /// Where the effective value was written.
    public let origin: ValueOrigin
    /// The values it replaced, oldest first, each with its level and mark.
    public let overridden: [OverriddenValue]
    /// Set when the key has no effect under another key's effective value.
    public let notApplicable: NotApplicable?

    /// An origin record.
    public init(origin: ValueOrigin, overridden: [OverriddenValue], notApplicable: NotApplicable?) {
        self.origin = origin
        self.overridden = overridden
        self.notApplicable = notApplicable
    }

    /// The level the effective value came from.
    public var level: ConfigLevel { origin.level }
}

/// The origin of every key of an effective tree, in the order of a walk of that tree.
///
/// Which paths have a record:
/// - every scalar, null and replaced list (a list that is not a union list) by its own path;
/// - every mapping that has no entries in the effective tree;
/// - every union list by its path, whose origin is the latest level that wrote the list (a
///   union adds and overrides nothing, so `overridden` holds only the earlier versions of an
///   allow rule that a same-id rule replaced, on that element);
/// - every element of a union list by its index path, such as `run.network.deny[2]`.
///
/// A non-empty mapping has no record: its entries have theirs.
public struct EffectiveOrigins: Sendable, Equatable {
    /// The paths that have a record, in tree walk order.
    public let paths: [KeyPath]
    private let records: [KeyPath: KeyOrigin]

    /// Records in tree walk order. Duplicate paths keep the first record.
    public init(_ ordered: [(KeyPath, KeyOrigin)]) {
        var paths: [KeyPath] = []
        var records: [KeyPath: KeyOrigin] = [:]
        for (path, record) in ordered where records[path] == nil {
            paths.append(path)
            records[path] = record
        }
        self.paths = paths
        self.records = records
    }

    /// The record of `path`, or `nil` when the path has none.
    public subscript(path: KeyPath) -> KeyOrigin? { records[path] }

    /// The record of the dotted path `text`, such as `run.network.mode`, or `nil`.
    public subscript(text: String) -> KeyOrigin? {
        guard let path = try? KeyPath(parsing: text) else { return nil }
        return records[path]
    }

    /// Every record in tree walk order.
    public var all: [(path: KeyPath, origin: KeyOrigin)] {
        paths.compactMap { path in records[path].map { (path, $0) } }
    }

    /// The number of records.
    public var count: Int { paths.count }
}
