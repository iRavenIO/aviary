import AviaryKit
import AviaryWorkspace
import Foundation

/// Where one apply reads and writes (rulings H20, H21; survey "Files on disk").
public struct ApplyLocation: Sendable {
    /// The project folder, as recorded at run start.
    public var projectPath: String
    /// Device and inode of the project folder from the project's record (AI-17).
    public var projectIdentity: FolderIdentity
    /// Folders Aviary never writes into (`ShareRoot.swift`).
    public var forbidden: [FolderIdentity]
    /// The reviewed checkpoint, `runs/<id>/checkpoints/1/`: A is read from here.
    public var checkpointPath: String
    /// `runs/<id>/applies/<n>/`. An apply creates it and refuses when it exists.
    public var applyFolder: URL

    public init(
        projectPath: String, projectIdentity: FolderIdentity, forbidden: [FolderIdentity],
        checkpointPath: String, applyFolder: URL
    ) {
        self.projectPath = projectPath
        self.projectIdentity = projectIdentity
        self.forbidden = forbidden
        self.checkpointPath = checkpointPath
        self.applyFolder = applyFolder
    }

    /// The folder that holds the previous versions of the applied files (H19, H23).
    public var preFolder: URL { applyFolder.appendingPathComponent("pre") }
}

/// The rows a person selected, with their choices (H17, H18).
public struct ApplyRequest: Sendable {
    public var applyId: String
    public var runId: RunID
    public var changeSetId: String
    public var changes: [PlanChange]
    public var resolutions: [String: ConflictResolution]
    public var exclusions: Exclusions
    /// Folders that exist in the checkpoint; never removed (H19).
    public var checkpointFolders: Set<String>

    public init(
        applyId: String, runId: RunID, changeSetId: String, changes: [PlanChange],
        resolutions: [String: ConflictResolution] = [:], exclusions: Exclusions = Exclusions(),
        checkpointFolders: Set<String> = []
    ) {
        self.applyId = applyId
        self.runId = runId
        self.changeSetId = changeSetId
        self.changes = changes
        self.resolutions = resolutions
        self.exclusions = exclusions
        self.checkpointFolders = checkpointFolders
    }
}

/// A point between two steps of the engine, for the fault hooks of tests.
public enum ApplyStep: Hashable, Sendable {
    /// After the checks, before the journal is written.
    case beforeJournal
    /// The plan is on disk; operation `seq` has not started.
    case beforeOperation(Int)
    /// Operation `seq` is done on disk; its `done` mark is not written yet.
    case afterOperation(Int)
    /// Every operation is done; `end` is not written yet.
    case beforeEnd
    /// A write failed; the rollback has not started. A stop here leaves the state of a kill
    /// in the middle of a SafeFS call.
    case beforeRollback
    /// An undo (rollback, recovery or Undo) is about to reverse operation `seq`.
    case beforeUndo(Int)
}

/// Hooks that make the engine fail or stop at a chosen step. Production code passes none.
public struct ApplyFaults: Sendable {
    /// Called before each SafeFS call of the forward pass.
    public var safeFS: FaultPoint
    /// Called before each SafeFS call while operations are reversed or finished by recovery.
    public var undoSafeFS: FaultPoint
    /// Called before each journal step; a throw is a write error.
    public var journal: (@Sendable (JournalWriteStep) throws -> Void)?
    /// Returns true to stop the engine as a kill would: no rollback and no further record.
    /// The call then throws `ApplyError.stopped`.
    public var stop: (@Sendable (ApplyStep) -> Bool)?
    /// Replaces the free bytes of a volume, given a folder on it.
    public var freeBytes: (@Sendable (String) -> Int64?)?
    /// Replaces the volume's answer to "supports `RENAME_SWAP` and `RENAME_EXCL`".
    public var renameFlagsSupported: (@Sendable () -> Bool)?

    public init(
        safeFS: FaultPoint = .none, undoSafeFS: FaultPoint = .none,
        journal: (@Sendable (JournalWriteStep) throws -> Void)? = nil,
        stop: (@Sendable (ApplyStep) -> Bool)? = nil,
        freeBytes: (@Sendable (String) -> Int64?)? = nil,
        renameFlagsSupported: (@Sendable () -> Bool)? = nil
    ) {
        self.safeFS = safeFS
        self.undoSafeFS = undoSafeFS
        self.journal = journal
        self.stop = stop
        self.freeBytes = freeBytes
        self.renameFlagsSupported = renameFlagsSupported
    }

    func check(_ step: ApplyStep) throws {
        if stop?(step) == true { throw ApplyError.stopped(step) }
    }
}

/// Why the engine refused or stopped. Every refusal comes before the first change to the
/// project, unless the text says otherwise.
public enum ApplyError: Error, Equatable, Sendable {
    /// The project folder failed the checks of H20 (moved, replaced, forbidden, unreadable).
    case rootRefused(SafeFSError)
    /// The volume lacks `RENAME_SWAP` or `RENAME_EXCL` (review A2-7).
    case renameFlagsMissing
    /// Free space is below the bytes the apply writes (H22).
    case notEnoughSpace(needed: Int64, free: Int64)
    /// The apply folder exists already, or the journal or its folder could not be made.
    case applyFolder(String)
    /// The journal is damaged; nothing was changed (H22).
    case journalDamaged(String)
    /// The request does not fit the state: no interrupted apply, no `pre/`, an apply that
    /// did not finish.
    case invalidState(String)
    /// A test hook stopped the engine at this step, as a kill would.
    case stopped(ApplyStep)

    public var aviaryError: AviaryError {
        switch self {
        case .rootRefused(let error): return error.aviaryError
        case .notEnoughSpace: return AviaryError(.capacity, message: description)
        case .renameFlagsMissing, .journalDamaged, .invalidState:
            return AviaryError(.invalidState, message: description)
        case .applyFolder, .stopped: return AviaryError(.internal, message: description)
        }
    }

    public var description: String {
        switch self {
        case .rootRefused(let error):
            return "Apply refused: \(error.description) Nothing was written."
        case .renameFlagsMissing:
            return "The project's volume can't swap or move files without replacing them, "
                + "which Apply needs to keep your files safe. Nothing was written. Move the "
                + "project to an APFS volume to apply changes."
        case .notEnoughSpace(let needed, let free):
            return "Not enough free space to apply: \(needed) bytes needed, \(free) free. "
                + "Nothing was written. Free some space and try again."
        case .applyFolder(let text): return "Can't prepare the apply: \(text)"
        case .journalDamaged(let text):
            return "The apply journal is damaged (\(text)). Nothing was changed."
        case .invalidState(let text): return text
        case .stopped(let step): return "Stopped at \(step)."
        }
    }
}

/// What became of one selected row.
public struct ApplyRowReport: Equatable, Sendable {
    public var path: String
    public var oldPath: String?
    public var keptBothPath: String?
    public var verdict: PlanVerdict
    public var outcome: PlanOutcome
    /// The decision the row got; nil when it stays `pending`.
    public var decision: ChangeDecision?
}

/// A path the engine left alone because it does not hold what the engine expected, or a
/// temporary file it could not settle. The person decides what to do with it.
public struct KeptPath: Equatable, Sendable {
    public var path: String
    public var reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

/// The result of an apply, a recovery or an undo.
public enum ApplyStatus: Equatable, Sendable {
    /// Every planned operation is done; the journal has `end`.
    case applied
    /// A write failed and the project was put back as it was before Apply (H22). `kept`
    /// lists what could not be put back.
    case rolledBack(AviaryError)
    /// Recovery or Undo reversed the operations.
    case undone
}

public struct ApplyReport: Equatable, Sendable {
    public var applyId: String
    public var status: ApplyStatus
    public var rows: [ApplyRowReport]
    public var kept: [KeptPath]
    /// What to write to the database, nil when nothing changes there.
    public var store: ApplyStoreUpdate?
    /// True when a reversal of a rollback or an Undo failed for a reason other than a change
    /// by someone else (a full disk, for example). The journal then stays interrupted, so
    /// recovery offers Finish or Undo again; `kept` names the paths (review B-1).
    public var undoPending: Bool = false
}

/// A complete journal that has no `applies` row yet (review B-2), with the update rebuilt
/// from `rows.json` and the journal, or the reason it could not be rebuilt.
public struct UnrecordedApply: Sendable {
    public var folder: URL
    public var update: Result<ApplyStoreUpdate, ApplyError>
}

/// What the person resolves before Apply (H17, H18).
public struct ApplyReview: Equatable, Sendable {
    public var plan: ApplyPlan
    /// Rows with a conflict and no usable choice yet.
    public var conflicts: [String]
}

/// Recovery's choices for an interrupted apply (H22, H25).
public enum ResumeChoice: String, Sendable, Codable {
    case finish
    case undo
}

/// The state of one apply folder, for the daemon at start (H22).
public enum ApplyJournalState: Equatable, Sendable {
    /// No journal: the apply stopped before its plan was on disk, nothing was written.
    case none
    case complete
    case rolledBack
    /// Offer Finish or Undo.
    case interrupted
    case damaged(String)
}

/// Rows to record, computed by the engine and written by `GRDB.Database.recordApply`.
public struct ApplyStoreUpdate: Equatable, Sendable {
    public var applyId: String
    public var runId: RunID
    public var changeSetId: String
    public var ts: EpochMicroseconds
    /// The `applies` row to insert, nil for an undo.
    public var apply: Apply?
    /// Decisions to set, by row path.
    public var decisions: [String: ChangeDecision]
    /// Set `undoneAt` on the apply.
    public var undone: Bool
}
