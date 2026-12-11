import AviaryKit
import Foundation
import GRDB

// The carry of a run's undecided change set into the run that resumes it (migration 11). Every
// function runs in the caller's transaction.

extension GRDB.Database {
    /// Marks the change set of run `source` carried into run `target` and returns its rows.
    /// Refused unless the source's Changes are undecided (`pending` or `partial`) and it has
    /// exactly one final change set. Its rows are not changed.
    public func carryChanges(runId source: RunID, into target: RunID) throws -> [Change] {
        guard let run = try run(id: source) else {
            throw AviaryError(.notFound, message: "The run \(source.rawValue) does not exist.")
        }
        guard run.changeStatus == .pending || run.changeStatus == .partial else {
            throw AviaryError(
                .invalidState,
                message: "The changes of the run \(source.rawValue) are no longer undecided, so "
                    + "they can't be carried into the resumed run.")
        }
        let finals = try changeSets(runId: source).filter { !$0.isLive }
        guard finals.count == 1, let set = finals.first else {
            throw AviaryError(
                .invalidState,
                message: "The run \(source.rawValue) has no single change set to carry.")
        }
        try execute(
            sql: "UPDATE runs SET changeStatus = ?, carriedInto = ? WHERE id = ?",
            arguments: [RunChangeStatus.carried.rawValue, target.rawValue, source.rawValue])
        return try Change.fetchAll(
            self, sql: "SELECT * FROM changes WHERE changesetId = ? ORDER BY path",
            arguments: [set.id])
    }

    /// Gives every run carried into `target` its change status back and removes the link.
    /// Returns how many there were.
    @discardableResult
    public func releaseCarried(into target: RunID) throws -> Int {
        try execute(
            sql: """
                UPDATE runs SET carriedInto = NULL, changeStatus = \(Migration0011.releasedStatus)
                WHERE carriedInto = ?
                """, arguments: [target.rawValue])
        return changesCount
    }

    /// Before run `id` is deleted, in the delete's transaction (review S1): the runs carried
    /// into it follow the run `id` was carried into itself, so a later run that holds their
    /// changes keeps them alone. When `id` was not carried on, they stay carried if `id` applied
    /// any change (those files are in the project now, and must not be asked about again);
    /// else they get their status back.
    public func handOverCarried(deleting id: RunID) throws {
        if let next = try carriedInto(runId: id) {
            try execute(
                sql: "UPDATE runs SET carriedInto = ? WHERE carriedInto = ?",
                arguments: [next.rawValue, id.rawValue])
            return
        }
        let applied =
            try Bool.fetchOne(
                self,
                sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM changes c JOIN changesets s ON s.id = c.changesetId
                        WHERE s.runId = ? AND s.checkpointN <> 0 AND c.decision = 'applied')
                    """, arguments: [id.rawValue]) ?? false
        if !applied { try releaseCarried(into: id) }
    }

    /// The run the change set of `runId` was carried into, or nil.
    public func carriedInto(runId: RunID) throws -> RunID? {
        try String.fetchOne(
            self, sql: "SELECT carriedInto FROM runs WHERE id = ?", arguments: [runId.rawValue]
        ).flatMap(RunID.init(rawValue:))
    }
}
