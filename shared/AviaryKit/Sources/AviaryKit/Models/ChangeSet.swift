import Foundation

public enum ChangeSetState: String, Sendable, Codable, CaseIterable {
    case pending, partial, applied, discarded

    /// Ruling H24, the one function that derives a state. A row that is `pending` or `held` is
    /// undecided. Any undecided and no applied gives `pending`; any undecided and some applied
    /// gives `partial`; none undecided and some applied gives `applied`; none undecided and none
    /// applied gives `discarded` (also for no rows: use `runStatus` for the run's chip).
    public static func derive<S: Sequence>(decisions: S) -> ChangeSetState
    where S.Element == ChangeDecision {
        var undecided = false
        var applied = false
        for decision in decisions {
            switch decision {
            case .pending, .held: undecided = true
            case .applied: applied = true
            case .skipped, .discarded: break
            }
        }
        switch (undecided, applied) {
        case (true, false): return .pending
        case (true, true): return .partial
        case (false, true): return .applied
        case (false, false): return .discarded
        }
    }

    /// The run's change status for a change set: `none` when there are no rows (H24).
    public static func runStatus<S: Sequence>(decisions: S) -> RunChangeStatus
    where S.Element == ChangeDecision {
        let all = Array(decisions)
        return all.isEmpty ? .none : derive(decisions: all).runStatus
    }

    public var runStatus: RunChangeStatus {
        switch self {
        case .pending: return .pending
        case .partial: return .partial
        case .applied: return .applied
        case .discarded: return .discarded
        }
    }
}

public enum CheckpointTrigger: String, Sendable, Codable, CaseIterable {
    case runEnd = "run-end"
    case stop
    // Reserved by the spec for later versions.
    case turn
    case manual
}

/// Spec 13.10, table `checkpoints` (key: runId, n).
public struct Checkpoint: Sendable, Equatable, Codable {
    public var runId: RunID
    public var n: Int
    public var ts: EpochMicroseconds
    public var trigger: CheckpointTrigger
    public var complete: Bool
    public var path: String?

    public init(
        runId: RunID, n: Int, ts: EpochMicroseconds, trigger: CheckpointTrigger,
        complete: Bool = false, path: String? = nil
    ) {
        self.runId = runId
        self.n = n
        self.ts = ts
        self.trigger = trigger
        self.complete = complete
        self.path = path
    }
}

/// When a changed file was first seen changed in a live run, and in which turn when the turn is
/// known. Kept in `changesets.stats` (M5 wave 5).
public struct ChangeFirstSeen: Sendable, Equatable, Codable {
    public var ts: EpochMicroseconds
    public var turn: Int?

    public init(ts: EpochMicroseconds, turn: Int? = nil) {
        self.ts = ts
        self.turn = turn
    }
}

/// The JSON in `changesets.stats`.
public struct ChangeSetStats: Sendable, Equatable, Codable {
    public var added: Int
    public var modified: Int
    public var modeChanged: Int
    public var deleted: Int
    public var renamed: Int
    public var typeChanged: Int
    public var addedLines: Int?
    public var removedLines: Int?
    /// Changes that carry at least one flag other than `ignored`.
    public var flagged: Int
    public var ignored: Int
    /// By path: when each file was first seen changed, for at most `maxFirstSeen` files. Nil
    /// for a change set made without it, so an older record still decodes.
    public var firstSeen: [String: ChangeFirstSeen]?
    /// The most files `firstSeen` names.
    public static let maxFirstSeen = 5000

    public init(
        added: Int = 0, modified: Int = 0, modeChanged: Int = 0, deleted: Int = 0,
        renamed: Int = 0, typeChanged: Int = 0, addedLines: Int? = nil, removedLines: Int? = nil,
        flagged: Int = 0, ignored: Int = 0, firstSeen: [String: ChangeFirstSeen]? = nil
    ) {
        self.firstSeen = firstSeen
        self.added = added
        self.modified = modified
        self.modeChanged = modeChanged
        self.deleted = deleted
        self.renamed = renamed
        self.typeChanged = typeChanged
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.flagged = flagged
        self.ignored = ignored
    }

    public var total: Int { added + modified + modeChanged + deleted + renamed + typeChanged }

    /// Counts the kinds and flags of `changes`. Line counts are left as given.
    public init(
        counting changes: [Change], addedLines: Int? = nil, removedLines: Int? = nil
    ) {
        self.init(addedLines: addedLines, removedLines: removedLines)
        for change in changes {
            switch change.kind {
            case .added: added += 1
            case .modified: modified += 1
            case .modeChanged: modeChanged += 1
            case .deleted: deleted += 1
            case .renamed: renamed += 1
            case .typeChanged: typeChanged += 1
            }
            if change.flags.contains(.ignored) { ignored += 1 }
            if !change.flags.subtracting([.ignored]).isEmpty { flagged += 1 }
        }
    }
}

/// Spec 13.10, table `changesets`.
public struct ChangeSet: Sendable, Equatable, Codable {
    /// The `checkpointN` of the change set of a run that is still running. It compares the
    /// run's baseline with its live workspace, can be neither applied nor discarded, and gives
    /// way to the final change set when the run ends.
    public static let liveCheckpointN = 0
    /// True for the change set of a run that is still running.
    public var isLive: Bool { checkpointN == Self.liveCheckpointN }

    // Spec is silent: the id type; kept as text.
    public var id: String
    public var runId: RunID
    public var checkpointN: Int
    public var state: ChangeSetState
    public var incomplete: Bool
    public var stats: ChangeSetStats?
    public var createdAt: EpochMicroseconds
    public var decidedAt: EpochMicroseconds?

    public init(
        id: String, runId: RunID, checkpointN: Int, state: ChangeSetState,
        incomplete: Bool = false, stats: ChangeSetStats? = nil, createdAt: EpochMicroseconds,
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
