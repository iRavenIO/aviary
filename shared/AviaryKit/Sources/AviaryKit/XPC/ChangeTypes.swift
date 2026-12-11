import Foundation

// The Changes group of spec 14.1 and `fileDiff` of the Reading group (M4 plan task 11, rulings
// H16 and H22 to H25). Each request names the run, and the daemon checks that every id it holds
// belongs to that run. A path is always the `path` of a row of the run's change set, never a
// path on the Mac.

/// The text H4 puts on a change set whose checkpoint is incomplete.
public enum ChangeSetWarning {
    public static let incomplete = "The agent's last writes may be missing."
}

/// The person's choice for a conflicting row (H18).
public enum ChangeResolution: String, Codable, Sendable, Equatable, CaseIterable {
    case keepMine
    case takeAgents
    case keepBoth
}

/// The two choices for an interrupted apply (H22, H25).
public enum ResumeApplyChoice: String, Codable, Sendable, Equatable, CaseIterable {
    case finish
    case undo
}

/// An apply that a crash cut short. The change set offers Finish and Undo for it (H22).
public struct InterruptedApply: Codable, Sendable, Equatable {
    public var applyId: String
    public var choices: [ResumeApplyChoice]

    public init(applyId: String, choices: [ResumeApplyChoice] = ResumeApplyChoice.allCases) {
        self.applyId = applyId
        self.choices = choices
    }
}

/// One change set as the client sees it.
public struct ChangeSetSummary: Codable, Sendable, Equatable {
    public var changeSet: ChangeSet
    /// The number of rows.
    public var total: Int
    /// `ChangeSetWarning.incomplete` when the checkpoint is incomplete (H4).
    public var warning: String?
    /// Applies of this change set that need Finish or Undo before anything else (H22, H25).
    public var interrupted: [InterruptedApply]
    /// The apply Undo would reverse: the run's latest apply that is not undone, when it
    /// belongs to this change set (H23, H34).
    public var undoableApplyId: String?
    /// Amendment C68 (XPC 31): for a live change set, true when it can be applied now: the
    /// agent's turn has ended, the set is of that turn end, and no newer listing is on its way.
    /// Nil for a final change set and from an older daemon; nil reads as false.
    public var applicableLive: Bool?
    /// Amendment C68: the turn the live change set was made at. An apply of a live set names it
    /// in `ApplyChangesRequest.liveTurn`. Nil for a final change set or a turn with no number.
    public var liveTurn: Int?
    /// The run that resumed this set's run and took its undecided changes. The set is then
    /// shown, never applied, discarded or undone. Nil when it was not carried, and from an
    /// older daemon.
    public var carriedInto: String?

    /// The words the Changes tab shows for a carried set, and the reason its actions are off.
    public static let carriedText = "Carried into the resumed run"

    public init(
        changeSet: ChangeSet, total: Int, warning: String? = nil,
        interrupted: [InterruptedApply] = [], undoableApplyId: String? = nil,
        applicableLive: Bool? = nil, liveTurn: Int? = nil, carriedInto: String? = nil
    ) {
        self.carriedInto = carriedInto
        self.changeSet = changeSet
        self.total = total
        self.warning = warning
        self.interrupted = interrupted
        self.undoableApplyId = undoableApplyId
        self.applicableLive = applicableLive
        self.liveTurn = liveTurn
    }
}

/// One row of a change set. The path comes twice (H15, S-3): raw, and with markers in place of
/// hidden characters.
public struct ChangeRow: Codable, Sendable, Equatable {
    public var change: Change
    public var displayPath: String
    public var displayOldPath: String?
    /// When the file was first seen changed, and in which turn when known. Nil when the daemon
    /// does not say (an older daemon, or a change set made without it).
    public var firstSeenAt: EpochMicroseconds?
    public var firstSeenTurn: Int?

    public init(change: Change, firstSeen: ChangeFirstSeen? = nil) {
        firstSeenAt = firstSeen?.ts
        firstSeenTurn = firstSeen?.turn
        self.change = change
        displayPath = ChangePathDisplay.display(change.path)
        displayOldPath = change.oldPath.map(ChangePathDisplay.display)
    }
}

/// `changeSet(id)`: one page of rows, ordered by path bytes.
public struct ChangeSetRequest: Codable, Sendable, Equatable {
    public static let defaultLimit = 1000
    public static let maxLimit = 5000

    public var runId: String
    public var changeSetId: String
    /// The last path of the previous page; nil for the first page.
    public var after: String?
    public var limit: Int

    public init(
        runId: String, changeSetId: String, after: String? = nil,
        limit: Int = ChangeSetRequest.defaultLimit
    ) {
        self.runId = runId
        self.changeSetId = changeSetId
        self.after = after
        self.limit = limit
    }
}

/// The reply of `changeSet`.
public struct ChangeSetPage: Codable, Sendable, Equatable {
    public var summary: ChangeSetSummary
    public var rows: [ChangeRow]
    /// Pass as `after` for the next page; nil on the last page.
    public var nextAfter: String?

    public init(summary: ChangeSetSummary, rows: [ChangeRow], nextAfter: String? = nil) {
        self.summary = summary
        self.rows = rows
        self.nextAfter = nextAfter
    }
}

/// A change set of a run, for `discard`.
public struct ChangeSetRef: Codable, Sendable, Equatable {
    public var runId: String
    public var changeSetId: String

    public init(runId: String, changeSetId: String) {
        self.runId = runId
        self.changeSetId = changeSetId
    }
}

/// `apply(id, selections, resolutions)`. `selections` are row paths of the change set.
public struct ApplyChangesRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var changeSetId: String
    public var selections: [String]
    /// The choice per conflicting row, keyed by the row's path (H18).
    public var resolutions: [String: ChangeResolution]
    /// Amendment C68 (XPC 31): the turn of the live change set the person reviewed
    /// (`ChangeSetSummary.liveTurn`). Required for a live set, which the daemon applies only at
    /// the end of that turn; nil for a final change set and from an older client.
    public var liveTurn: Int?

    public init(
        runId: String, changeSetId: String, selections: [String],
        resolutions: [String: ChangeResolution] = [:], liveTurn: Int? = nil
    ) {
        self.runId = runId
        self.changeSetId = changeSetId
        self.selections = selections
        self.resolutions = resolutions
        self.liveTurn = liveTurn
    }
}

/// An apply of a run, for `undo`.
public struct ApplyRef: Codable, Sendable, Equatable {
    public var runId: String
    public var applyId: String

    public init(runId: String, applyId: String) {
        self.runId = runId
        self.applyId = applyId
    }
}

/// `resumeApply(applyId, choice)` (amendment C11).
public struct ResumeApplyRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var applyId: String
    public var choice: ResumeApplyChoice

    public init(runId: String, applyId: String, choice: ResumeApplyChoice) {
        self.runId = runId
        self.applyId = applyId
        self.choice = choice
    }
}

/// How an apply, an Undo or a resume ended.
public enum ApplyResultStatus: String, Codable, Sendable, Equatable {
    /// Every planned write is done.
    case applied
    /// A write failed or a row changed at write time; the project is as it was (H22, H34).
    case rolledBack
    /// Undo or the Undo of a resume reversed the writes.
    case undone
}

/// What became of one selected row.
public enum ApplyRowOutcome: String, Codable, Sendable, Equatable {
    /// Written, deleted or given its new mode.
    case applied
    /// The project already held the agent's version; nothing was written.
    case alreadyEqual
    /// Keep mine.
    case skipped
    /// A conflict with no usable choice: nothing was written (H18).
    case conflict
    /// Keep both found no free name (H18).
    case failed
    /// Never written (H12, H20).
    case refused
}

public struct ApplyRowResult: Codable, Sendable, Equatable {
    public var path: String
    public var oldPath: String?
    /// For Keep both, where the agent's version was written.
    public var keptBothPath: String?
    public var outcome: ApplyRowOutcome
    /// The decision the row has now; nil when it stays pending.
    public var decision: ChangeDecision?
    /// Why a row was refused or failed.
    public var reason: String?

    public init(
        path: String, oldPath: String? = nil, keptBothPath: String? = nil,
        outcome: ApplyRowOutcome, decision: ChangeDecision? = nil, reason: String? = nil
    ) {
        self.path = path
        self.oldPath = oldPath
        self.keptBothPath = keptBothPath
        self.outcome = outcome
        self.decision = decision
        self.reason = reason
    }
}

/// A path Aviary left alone because someone else changed it, or a temporary file it could not
/// settle (AI-11, H34).
public struct KeptFile: Codable, Sendable, Equatable {
    public var path: String
    public var reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

/// The reply of `apply`, `undo` and `resumeApply`.
public struct ApplyResult: Codable, Sendable, Equatable {
    public var applyId: String
    public var status: ApplyResultStatus
    /// The reason of a rollback (H22): `capacity` for a full disk, else `internal` or the
    /// error of the row that stopped the apply (H34).
    public var error: AviaryError?
    public var rows: [ApplyRowResult]
    public var kept: [KeptFile]
    /// True when a reversal could not finish: the apply stays interrupted and the change set
    /// offers Finish and Undo again.
    public var undoPending: Bool
    /// The change set after the call.
    public var changeSet: ChangeSetSummary?

    public init(
        applyId: String, status: ApplyResultStatus, error: AviaryError? = nil,
        rows: [ApplyRowResult] = [], kept: [KeptFile] = [], undoPending: Bool = false,
        changeSet: ChangeSetSummary? = nil
    ) {
        self.applyId = applyId
        self.status = status
        self.error = error
        self.rows = rows
        self.kept = kept
        self.undoPending = undoPending
        self.changeSet = changeSet
    }
}

/// `fileDiff(runId, path, checkpoint)` (H16). Checkpoint 1 is the run's final checkpoint (H2);
/// checkpoint 0 is the live workspace of a run that is still running.
public struct FileDiffRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var path: String
    public var checkpoint: Int

    public init(runId: String, path: String, checkpoint: Int = 1) {
        self.runId = runId
        self.path = path
        self.checkpoint = checkpoint
    }
}

public enum DiffLineOp: String, Codable, Sendable, Equatable {
    case context
    case removed
    case added
}

public struct DiffLine: Codable, Sendable, Equatable {
    public var op: DiffLineOp
    public var text: String

    public init(op: DiffLineOp, text: String) {
        self.op = op
        self.text = text
    }
}

public struct DiffHunk: Codable, Sendable, Equatable {
    public var baseStart: Int
    public var baseLines: Int
    public var headStart: Int
    public var headLines: Int
    public var lines: [DiffLine]

    public init(baseStart: Int, baseLines: Int, headStart: Int, headLines: Int, lines: [DiffLine]) {
        self.baseStart = baseStart
        self.baseLines = baseLines
        self.headStart = headStart
        self.headLines = headLines
        self.lines = lines
    }
}

/// The reply of `fileDiff`: the text diff, or "binary changed" with sizes and hashes (H16).
public struct FileDiffReply: Codable, Sendable, Equatable {
    public var path: String
    public var displayPath: String
    public var hunks: [DiffHunk]
    public var binary: Bool
    /// The diff passed av-diff's cap of 2 MiB, or a line was cut (H6).
    public var truncated: Bool
    /// Why there is no text diff besides binary content: `symlink`, `special`, `folder` or
    /// `absent`.
    public var reason: String?
    public var baseHash: String?
    public var headHash: String?
    public var baseSize: Int64?
    public var headSize: Int64?

    public init(
        path: String, hunks: [DiffHunk], binary: Bool = false, truncated: Bool = false,
        reason: String? = nil, baseHash: String? = nil, headHash: String? = nil,
        baseSize: Int64? = nil, headSize: Int64? = nil
    ) {
        self.path = path
        displayPath = ChangePathDisplay.display(path)
        self.hunks = hunks
        self.binary = binary
        self.truncated = truncated
        self.reason = reason
        self.baseHash = baseHash
        self.headHash = headHash
        self.baseSize = baseSize
        self.headSize = headSize
    }
}

/// The display form of a path (H15, S-3): each hidden character becomes a visible marker such
/// as `\u{202E}`, so a name never reorders or hides text on screen.
public enum ChangePathDisplay {
    /// The characters of H15: C0 and C1 controls, bidirectional controls, zero-width
    /// characters, U+2060 and U+FEFF.
    public static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00..<0x20, 0x7F...0x9F: true
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2060, 0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }

    public static func display(_ path: String) -> String {
        var out = ""
        for scalar in path.unicodeScalars {
            if isHidden(scalar) {
                out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            } else if scalar == "\\" {
                // A real backslash is doubled, so a marker can never be a file's own text.
                out += "\\\\"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

// MARK: File history (ruling E71). Protocol 7.

/// One version of a file in a run's workspace, as the daemon's watcher saw it (E70).
public struct FileVersion: Codable, Sendable, Equatable {
    public var path: String
    /// 1, 2, 3 ... per path.
    public var seq: Int
    public var ts: EpochMicroseconds
    /// `create`, `change` or `delete`.
    public var op: String
    public var size: Int64
    /// True when the content was kept, so a diff against it is possible.
    public var stored: Bool

    public init(
        path: String, seq: Int, ts: EpochMicroseconds, op: String, size: Int64, stored: Bool
    ) {
        self.path = path
        self.seq = seq
        self.ts = ts
        self.op = op
        self.size = size
        self.stored = stored
    }
}

/// `fileHistory(runId, path?)`: the versions of one path, or of every path of the run.
public struct FileHistoryRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var path: String?

    public init(runId: String, path: String? = nil) {
        self.runId = runId
        self.path = path
    }
}

/// The reply of `fileHistory`: oldest first for one path; by time for every path.
public struct FileHistoryReply: Codable, Sendable, Equatable {
    /// The most versions one reply holds.
    public static let maxVersions = 5_000

    public var versions: [FileVersion]
    /// True when the run has more versions than the reply holds.
    public var truncated: Bool

    public init(versions: [FileVersion], truncated: Bool = false) {
        self.versions = versions
        self.truncated = truncated
    }
}

/// `fileVersionDiff(runId, path, seq)`: the version `seq` against the one before it, or against
/// the run's baseline when it is the first. The reply is a `FileDiffReply`.
public struct FileVersionDiffRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var path: String
    public var seq: Int

    public init(runId: String, path: String, seq: Int) {
        self.runId = runId
        self.path = path
        self.seq = seq
    }
}
