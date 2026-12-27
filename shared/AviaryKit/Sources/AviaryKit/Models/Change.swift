import Foundation

/// Change set kinds: added, modified, mode changed, deleted, renamed, type changed.
public enum ChangeKind: String, Sendable, Codable, CaseIterable {
    case added
    case modified
    case modeChanged = "mode-changed"
    case deleted
    case renamed
    case typeChanged = "type-changed"
}

/// `held` stays in the schema and is not written in v1.
public enum ChangeDecision: String, Sendable, Codable, CaseIterable {
    case pending, held, applied, skipped, discarded
}

/// The marks the daemon puts on a change.
public enum ChangeFlag: String, Sendable, Codable, CaseIterable, Comparable {
    case protected
    case executableAdded
    case symlink
    case special
    case hiddenChars
    case large
    case binary
    case ignored
    case notAppliable

    public static func < (a: ChangeFlag, b: ChangeFlag) -> Bool { a.rawValue < b.rawValue }
}

/// Table `changes` (key: changesetId, path).
///
/// The table has no column for the old path of a rename or for the reason a change is not
/// appliable, nor for the permissions before the change. They travel in the `flags` column,
/// which holds a JSON object with the keys `flags`, `oldPath`, `reason` and `baseMode`. No migration is needed.
public struct Change: Sendable, Equatable, Codable {
    public var changesetId: String
    public var path: String
    public var kind: ChangeKind
    public var flags: Set<ChangeFlag>
    /// The path before a `renamed` change.
    public var oldPath: String?
    /// Why a `notAppliable` change cannot be applied.
    public var reason: String?
    public var baseHash: String?
    public var agentHash: String?
    public var mode: Int?
    /// The permissions before the change, only when they are not `mode`.
    public var baseMode: Int?
    public var decision: ChangeDecision

    public init(
        changesetId: String, path: String, kind: ChangeKind, flags: Set<ChangeFlag> = [],
        oldPath: String? = nil, reason: String? = nil,
        baseHash: String? = nil, agentHash: String? = nil, mode: Int? = nil,
        baseMode: Int? = nil, decision: ChangeDecision = .pending
    ) {
        self.changesetId = changesetId
        self.path = path
        self.kind = kind
        self.flags = flags
        self.oldPath = oldPath
        self.reason = reason
        self.baseHash = baseHash
        self.agentHash = agentHash
        self.mode = mode
        self.baseMode = baseMode
        self.decision = decision
    }
}
