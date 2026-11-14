/// Where one value of the effective configuration was written (spec 13.3, 4.6).
public struct ValueOrigin: Sendable, Hashable, Codable {
    /// The level the value came from.
    public let level: ConfigLevel
    /// The file, line and column of the value. For a value set by expanding `run.profile`, the
    /// mark of that profile's value.
    public let mark: SourceMark
    /// The mark of the key that names the value; `nil` for list elements.
    public let keyMark: SourceMark?
    /// Set when the value came from expanding this profile at `level` (spec 7.3, 13.3).
    public let profile: SecurityProfile?

    /// An origin.
    public init(
        level: ConfigLevel, mark: SourceMark, keyMark: SourceMark?, profile: SecurityProfile? = nil
    ) {
        self.level = level
        self.mark = mark
        self.keyMark = keyMark
        self.profile = profile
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
    /// Set when the key has no effect under another key's effective value (spec 13.3).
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
