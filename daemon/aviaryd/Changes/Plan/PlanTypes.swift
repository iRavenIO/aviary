import AviaryKit
import AviaryWorkspace

/// What one path holds, as the planner sees it: the baseline (B), the agent's checkpoint (A)
/// or the project as the caller observed it (Y). Rulings H17 and H11.
public enum PlanPathState: Hashable, Sendable {
    case absent
    /// A regular file: SHA-256 as 64 lowercase hex digits, and the mode. Only the read, write
    /// and execute bits count (H17); the planner drops the others.
    case file(hash: String, mode: UInt16)
    case directory
    case symlink
    /// A FIFO, socket, device or anything else that is not a file, folder or link.
    case other
}

/// The person's choice for a conflicting row (H18).
public enum ConflictResolution: String, Sendable, Codable, CaseIterable {
    case keepMine
    case takeAgents
    case keepBoth
}

/// One selected row of a change set, with B and A for its path.
///
/// For `renamed`, `oldPath` is the path before the rename, `base` is B at `oldPath` and `agent`
/// is A at `path`. B at `path` and A at `oldPath` are absent by the definition of a rename
/// (H11: one deleted and one added path).
public struct PlanChange: Sendable, Equatable {
    public var path: String
    public var kind: ChangeKind
    public var oldPath: String?
    public var base: PlanPathState
    public var agent: PlanPathState
    /// The flags of the change set row. `notAppliable`, `symlink` and `special` refuse it.
    public var flags: Set<ChangeFlag>
    /// The change set's reason for a `notAppliable` row.
    public var reason: String?

    public init(
        path: String, kind: ChangeKind, oldPath: String? = nil, base: PlanPathState,
        agent: PlanPathState, flags: Set<ChangeFlag> = [], reason: String? = nil
    ) {
        self.path = path
        self.kind = kind
        self.oldPath = oldPath
        self.base = base
        self.agent = agent
        self.flags = flags
        self.reason = reason
    }
}

/// Everything the planner needs. It reads no file: the caller observes the project and passes
/// plain values; the executor checks each one again before it acts (H17, H20).
public struct ApplyPlanInput: Sendable {
    /// The rows the person selected.
    public var changes: [PlanChange]
    /// Y per path, for every path of a row and every folder above one. A path that is missing
    /// here counts as absent.
    public var project: [String: PlanPathState]
    /// The names in each project folder the caller listed, keyed by the folder's path (`""` is
    /// the root). Used for name collisions (AI-6), Keep both names and folder removal. A folder
    /// that is not listed is never removed.
    public var folderEntries: [String: [String]]
    /// Folders that exist in the checkpoint. Such a folder is never removed (H19).
    public var checkpointFolders: Set<String>
    /// The person's choice per conflicting row, keyed by the row's `path`.
    public var resolutions: [String: ConflictResolution]
    /// The run's exclusion patterns (spec 9.11). The daemon checks every path again (H13).
    public var exclusions: Exclusions
    /// The seed of the temporary names. The executor passes a random value and records the
    /// names in the journal; the same seed gives the same names.
    public var tempSeed: UInt64

    public init(
        changes: [PlanChange], project: [String: PlanPathState] = [:],
        folderEntries: [String: [String]] = [:], checkpointFolders: Set<String> = [],
        resolutions: [String: ConflictResolution] = [:], exclusions: Exclusions = Exclusions(),
        tempSeed: UInt64 = 0
    ) {
        self.changes = changes
        self.project = project
        self.folderEntries = folderEntries
        self.checkpointFolders = checkpointFolders
        self.resolutions = resolutions
        self.exclusions = exclusions
        self.tempSeed = tempSeed
    }
}

/// Why a row is never written (H12, H7, H20, AI-4, AI-5, AI-6).
public enum PlanRefusal: Hashable, Sendable {
    /// The change set marked the row `notAppliable`, `symlink` or `special`, with its reason.
    case flagged(String)
    case typeChanged
    case symlink
    case special
    /// B or A of the row is a folder: folders are not changes (H11).
    case folder
    case excluded(String)
    /// A path part is `.git` in some letter case (H7).
    case gitPath
    /// The name has the form of the engine's own temporary names.
    case temporaryName
    case invalidPath(String)
    /// The row contradicts its kind or carries a malformed hash.
    case invalidInput(String)
    /// Another selected row names the same path, or one that folds to it.
    case collidesWithOtherChange(String)
    /// A folder on the path is a file another row writes.
    case underWrittenFile(String)
    /// A folder on the path is a link, a special file, or a file the apply does not delete.
    case folderOnPathNotFolder(String)
    /// Y at the path is a folder, link or special file that this apply does not remove.
    case projectPathNotRegular
    /// A different name in the project folds to the same name (AI-6).
    case nameCollision(String)
    /// A file or folder in the way is not removed by this apply.
    case blockedBy(String)
}

/// The rule of H17 for a row.
public enum PlanVerdict: Hashable, Sendable {
    /// Y equals B: write A, delete, or change the mode.
    case clean
    /// Y equals A: nothing to write; the row becomes `applied`.
    case alreadyEqual
    /// Y is neither: the person's choice decides.
    case conflict
    case notAppliable(PlanRefusal)
}

/// What the apply does with a row.
public enum PlanOutcome: Hashable, Sendable {
    /// The row's operations are in the plan; when they are done it becomes `applied`.
    case write
    /// Nothing to write; it becomes `applied`.
    case markApplied
    /// Keep mine: nothing is written; it becomes `skipped`.
    case skipped
    /// A conflict with no choice: nothing is written; it is returned as `conflict` (H18).
    case unresolved
    /// Keep both was chosen where A or Y is absent: treated as no choice (H18).
    case keepBothNotOffered
    /// Keep both found no free name up to `name.aviary-99.ext`: the row fails (H18).
    case keepBothNoFreeName
    case refused
}

public struct PlannedFile: Equatable, Sendable {
    public var path: String
    public var oldPath: String?
    public var verdict: PlanVerdict
    /// The choice that was used, nil when none applied.
    public var resolution: ConflictResolution?
    public var outcome: PlanOutcome
    /// For Keep both, the path A is written to.
    public var keptBothPath: String?
    /// Sequence numbers of this row's operations. The content of every `write` is A, read
    /// from `path` in the checkpoint.
    public var operations: [Int]

    /// The decision the row gets when its operations succeed; nil when it stays `pending`.
    public var decision: ChangeDecision? {
        switch outcome {
        case .write, .markApplied: return .applied
        case .skipped: return .skipped
        case .unresolved, .keepBothNotOffered, .keepBothNoFreeName, .refused: return nil
        }
    }
}

public struct ApplyPlan: Equatable, Sendable {
    /// One entry per input row, in a fixed order (by path bytes).
    public var files: [PlannedFile]
    /// In H19 order: deletions deepest first, removal of emptied folders deepest first,
    /// creation of folders parents first, writes, mode changes. `seq` is the index.
    public var operations: [JournalOperation]
}
