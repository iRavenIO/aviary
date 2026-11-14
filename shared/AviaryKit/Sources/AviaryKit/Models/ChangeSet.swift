import Foundation

public enum ChangeSetState: String, Sendable, Codable, CaseIterable {
    case pending, partial, applied, discarded
}

public enum CheckpointTrigger: String, Sendable, Codable, CaseIterable {
    case runEnd = "run-end"
    case stop
    // Reserved by the spec for later versions.
    case turn
    case manual
}

/// Spec 13.10, table `changesets`.
public struct ChangeSet: Sendable, Equatable, Codable {
    // Spec is silent: the id type; kept as text.
    public var id: String
    public var runId: RunID
    public var checkpointN: Int
    public var state: ChangeSetState
    public var incomplete: Bool
    public var stats: RecordJSON?
    public var createdAt: EpochMicroseconds
    public var decidedAt: EpochMicroseconds?

    public init(
        id: String, runId: RunID, checkpointN: Int, state: ChangeSetState,
        incomplete: Bool = false, stats: RecordJSON? = nil, createdAt: EpochMicroseconds,
        decidedAt: EpochMicroseconds? = nil
    ) {
        self.id = id
        self.runId = runId
        self.checkpointN = checkpointN
        self.state = state
        self.incomplete = incomplete
        self.stats = stats
        self.createdAt = createdAt
        self.decidedAt = decidedAt
    }
}
