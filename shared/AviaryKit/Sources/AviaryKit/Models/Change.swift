import Foundation

/// Spec 9 (change set kinds): added, modified, mode changed, deleted, renamed, type changed.
public enum ChangeKind: String, Sendable, Codable, CaseIterable {
    case added
    case modified
    case modeChanged = "mode-changed"
    case deleted
    case renamed
    case typeChanged = "type-changed"
}

public enum ChangeDecision: String, Sendable, Codable, CaseIterable {
    case pending, held, applied, skipped, discarded
}

/// Spec 13.10, table `changes` (key: changesetId, path).
public struct Change: Sendable, Equatable, Codable {
    public var changesetId: String
    public var path: String
    public var kind: ChangeKind
    public var flags: RecordJSON?
    public var baseHash: String?
    public var agentHash: String?
    public var mode: Int?
    public var decision: ChangeDecision

    public init(
        changesetId: String, path: String, kind: ChangeKind, flags: RecordJSON? = nil,
        baseHash: String? = nil, agentHash: String? = nil, mode: Int? = nil,
        decision: ChangeDecision = .pending
    ) {
        self.changesetId = changesetId
        self.path = path
        self.kind = kind
        self.flags = flags
        self.baseHash = baseHash
        self.agentHash = agentHash
        self.mode = mode
        self.decision = decision
    }
}
