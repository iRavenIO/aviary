import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import GRDB

/// The resume of a run whose Changes are not decided: its undecided change set is carried into
/// the new run, which goes on from the old run's files (migration 11). A carried set is shown
/// and never applied, discarded or undone: its rows live on in the new run's change set.
extension ChangeService {
    /// Marks the change set of `source` carried into `run` and says how the new run's base and
    /// working copy follow the decisions already made. Takes the project's claim, so no apply,
    /// discard or Undo of `source` runs meanwhile. Refused while `source` is being deleted, has
    /// an interrupted apply, or its Changes are no longer undecided.
    public func carry(source: RunID, into run: RunID) async throws(AviaryError) -> WorkspaceCarry {
        let (_, project) = try await loadRun(source)
        let key = Self.rootKey(project, run: source)
        // Review N3: fail at once, in words about the resume. No waiting.
        do {
            try await claimAfterCleanup(key)
        } catch {
            throw AviaryError(
                .invalidState,
                message: "The run \(source.rawValue) can't be resumed right now: an apply, "
                    + "Undo or discard of this project is still running. Try again when it has "
                    + "ended.")
        }
        defer { release(key) }
        try refuseDeleting(source)
        try refuseInterrupted(source)
        let (rows, config) = try await db(write: true) { db in
            (
                try db.carryChanges(runId: source, into: run),
                try db.run(id: source)?.effectiveConfig
            )
        }
        // Review B1: from here until `carryBuilt` or `releaseCarry`, a delete of `source` is
        // refused, so its copies stay whole while the new workspace is made from them.
        carryBuilds[run] = source
        var carry = Self.workspaceCarry(source: source, rows: rows)
        // Review S2: the source's own exclusions, so the files they hid come back to the new
        // working copy before the new run's exclusions are applied.
        carry.sourceExclude = CheckpointRunSettings(effectiveConfig: config).exclude
        return carry
    }

    /// Review N1: why `source`'s undecided changes can't be carried, before a run exists, or nil.
    /// A decided row whose file name is not valid text is stored as `/base64:...`, and the new
    /// workspace is built from text paths only. Read only.
    public func carryProblem(source: RunID) async -> String? {
        let prefix = DiffPath.storedPrefix
        let found =
            (try? await db { db -> Bool in
                for set in try db.changeSets(runId: source) where !set.isLive {
                    let rows = try Change.fetchAll(
                        db, sql: "SELECT * FROM changes WHERE changesetId = ?",
                        arguments: [set.id])
                    for row in rows where row.decision != .pending && row.decision != .held {
                        if row.path.hasPrefix(prefix) || row.oldPath?.hasPrefix(prefix) == true {
                            return true
                        }
                    }
                }
                return false
            }) ?? false
        return found
            ? "one of its changed files has a name that is not valid text, so its undecided "
                + "changes can't be carried"
            : nil
    }

    /// The new workspace of `run` is made: its source may be deleted again.
    public func carryBuilt(into run: RunID) async { carryBuilds[run] = nil }

    /// Gives `source` its undecided Changes back when the carry into `run` did not happen, for
    /// a new run that failed before its workspace was made.
    public func releaseCarry(into run: RunID) async {
        carryBuilds[run] = nil
        _ = try? await db(write: true) { db in try db.releaseCarried(into: run) }
    }

    /// Review B1: refuses the delete of a run whose saved copies a new run is being built from.
    func refuseCarryBuild(_ run: RunID) throws(AviaryError) {
        guard carryBuilds.values.contains(run) else { return }
        throw AviaryError(
            .invalidState,
            message: "A resumed run is being made from this run's files. Delete it once that "
                + "run has started.")
    }

    /// At the end of `run`, and after a restart: when `run` took a run's undecided Changes but
    /// has no change set of its own, the source gets them back, so nothing is lost. Never
    /// throws; returns notes for the log.
    public func settleCarry(run: RunID) async -> [String] {
        do {
            let released = try await db(write: true) { db -> Int in
                let finals = try db.changeSets(runId: run).filter { !$0.isLive }
                guard finals.isEmpty else { return 0 }
                return try db.releaseCarried(into: run)
            }
            return released == 0
                ? [] : ["The undecided changes of the resumed run went back to it."]
        } catch {
            return ["The carried changes could not be settled: \(error.message)"]
        }
    }

    /// Refuses a write to the Changes of a run whose set was carried into another run.
    func refuseCarried(_ run: RunID) async throws(AviaryError) {
        guard let into = try await db({ try $0.carriedInto(runId: run) }) else { return }
        throw AviaryError(
            .invalidState,
            message: "\(ChangeSetSummary.carriedText) (\(into.rawValue)). Decide the changes "
                + "there.")
    }

    /// H24 decisions turned into the new run's workspace: an applied row's file is in the
    /// project now, so the new base takes the agent's version; a discarded or skipped row's
    /// file is not, so the new working copy takes the base version back. The old path of a
    /// rename follows its row. Undecided rows need nothing: they show again by themselves.
    static func workspaceCarry(source: RunID, rows: [Change]) -> WorkspaceCarry {
        var carry = WorkspaceCarry(source: source)
        for row in rows {
            let paths = [row.path] + (row.oldPath.map { [$0] } ?? [])
            switch row.decision {
            case .applied: carry.baseFromHead += paths
            case .discarded, .skipped: carry.workFromBase += paths
            case .pending, .held: break
            }
        }
        return carry
    }

    /// Review N2: a final set shows the incomplete warning when its own flag is set or when a
    /// run carried into this one (directly or through a chain) has an incomplete set. A
    /// released carry leaves no link, so it leaves no warning.
    static func carriedIncomplete(_ set: ChangeSet, _ db: GRDB.Database) throws -> ChangeSet {
        guard !set.incomplete, !set.isLive else { return set }
        let found =
            try Bool.fetchOne(
                db,
                sql: """
                    WITH RECURSIVE src(id) AS (
                        SELECT id FROM runs WHERE carriedInto = ?
                        UNION
                        SELECT r.id FROM runs r JOIN src ON r.carriedInto = src.id)
                    SELECT EXISTS (
                        SELECT 1 FROM changesets
                        WHERE runId IN (SELECT id FROM src) AND incomplete = 1
                        AND checkpointN <> ?)
                    """,
                arguments: [set.runId.rawValue, ChangeSet.liveCheckpointN]) ?? false
        guard found else { return set }
        var marked = set
        marked.incomplete = true
        return marked
    }

    /// A final set of a carried run: shown as carried, with no Undo to offer.
    static func carriedDecorated(_ summary: ChangeSetSummary, into: RunID?) -> ChangeSetSummary {
        guard let into, !summary.changeSet.isLive else { return summary }
        var decorated = summary
        decorated.carriedInto = into.rawValue
        decorated.undoableApplyId = nil
        return decorated
    }
}
