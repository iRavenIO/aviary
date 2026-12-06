import AviaryKit
import AviaryStorage
import GRDB

extension GRDB.Database {
    /// Writes an apply's outcome (H23, H24): the `applies` row, the row decisions (which
    /// derive the change set state) and `undoneAt`. Run it in one write transaction.
    ///
    /// Idempotent, so recovery can write the same update again: an apply row that exists is
    /// not inserted twice and its decisions are not set again; an undo of an apply that was
    /// never recorded, or is already undone, changes nothing.
    public func recordApply(_ update: ApplyStoreUpdate) throws {
        if let row = update.apply {
            guard try apply(id: row.id) == nil else { return }
            try insertApply(row)
        }
        if update.undone {
            guard let existing = try apply(id: update.applyId), existing.undoneAt == nil else {
                return
            }
            try setApplyUndone(id: update.applyId, at: update.ts)
        }
        var decisions = update.decisions
        // Amendment C68: the live set of an apply during a run is replaced at each turn end and
        // goes when the run ends. The decisions of its rows that are gone have nothing to mark;
        // the apply row and Undo stand without them. A final set keeps every row.
        let set = try changeSet(id: update.changeSetId)
        if set == nil || set?.isLive == true {
            let present = Set(
                try String.fetchAll(
                    self, sql: "SELECT path FROM changes WHERE changesetId = ?",
                    arguments: [update.changeSetId]))
            decisions = decisions.filter { present.contains($0.key) }
        }
        let grouped = Dictionary(grouping: decisions, by: \.value)
        for decision in grouped.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            let paths = (grouped[decision] ?? []).map(\.key).sorted()
            try setDecisions(
                changesetId: update.changeSetId, paths: paths, to: decision, at: update.ts)
        }
    }

    /// H23: only the latest apply of a run that is not undone can be undone.
    public func checkUndoAllowed(applyId: String, runId: RunID) throws {
        guard try latestApply(runId: runId)?.id == applyId else {
            throw AviaryError(
                .invalidState,
                message: "Only the latest apply of a run can be undone, and only once.")
        }
    }
}
