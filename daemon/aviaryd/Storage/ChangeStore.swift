import AviaryKit
import Foundation
import GRDB

// What M4 asks of the tables `checkpoints`, `changesets`, `changes` and `applies` (spec 13.10,
// rulings H2, H10, H23 and H24). Every function runs in the caller's transaction, so a function
// that writes several rows is atomic when the caller uses `AviaryDatabase.write`.

extension GRDB.Database {
    // MARK: Checkpoints

    public func insertCheckpoint(_ checkpoint: Checkpoint) throws {
        try checkpoint.insert(self)
    }

    public func checkpoint(runId: RunID, n: Int) throws -> Checkpoint? {
        try Checkpoint.fetchOne(self, key: ["runId": runId.rawValue, "n": n])
    }

    /// Marks a checkpoint complete. Throws `.notFound` when it does not exist.
    public func markCheckpointComplete(runId: RunID, n: Int) throws {
        try execute(
            sql: "UPDATE checkpoints SET complete = 1 WHERE runId = ? AND n = ?",
            arguments: [runId.rawValue, n])
        if changesCount == 0 {
            throw AviaryError(
                .notFound, message: "The checkpoint \(n) of run \(runId.rawValue) does not exist.")
        }
    }

    // MARK: Change sets

    /// Inserts a change set and all its changes in the caller's transaction. The state comes
    /// from the decisions of `changes` (H24), whatever `changeSet.state` says, and `decidedAt`
    /// is set when no row is undecided. The run's `changeStatus` follows. Throws `.notFound`
    /// when the run has no row. Returns the stored change set.
    @discardableResult
    public func insertChangeSet(
        _ changeSet: ChangeSet, changes: [Change], batchSize: Int = 1000
    ) throws -> ChangeSet {
        var stored = changeSet
        let decisions = changes.map(\.decision)
        stored.state = ChangeSetState.derive(decisions: decisions)
        let undecided = decisions.contains { $0 == .pending || $0 == .held }
        stored.decidedAt = undecided ? nil : (changeSet.decidedAt ?? changeSet.createdAt)
        try stored.insert(self)
        var start = 0
        let size = max(1, batchSize)
        while start < changes.count {
            let end = min(start + size, changes.count)
            for index in start..<end {
                var change = changes[index]
                change.changesetId = stored.id
                try change.insert(self)
            }
            start = end
        }
        try setRunChangeStatus(
            runId: stored.runId, ChangeSetState.runStatus(decisions: decisions))
        return stored
    }

    public func changeSet(id: String) throws -> ChangeSet? {
        try ChangeSet.fetchOne(self, key: id)
    }

    /// The change sets of a run, oldest first.
    public func changeSets(runId: RunID) throws -> [ChangeSet] {
        try ChangeSet.fetchAll(
            self, sql: "SELECT * FROM changesets WHERE runId = ? ORDER BY createdAt, id",
            arguments: [runId.rawValue])
    }

    /// One page of the changes of a change set, ordered by path (byte order). Pass the last path
    /// of the previous page as `after` to get the next page.
    public func changes(changesetId: String, after: String? = nil, limit: Int) throws -> [Change] {
        if let after {
            return try Change.fetchAll(
                self,
                sql: """
                    SELECT * FROM changes WHERE changesetId = ? AND path > ?
                    ORDER BY path LIMIT ?
                    """,
                arguments: [changesetId, after, limit])
        }
        return try Change.fetchAll(
            self, sql: "SELECT * FROM changes WHERE changesetId = ? ORDER BY path LIMIT ?",
            arguments: [changesetId, limit])
    }

    public func changeCount(changesetId: String) throws -> Int {
        try Int.fetchOne(
            self, sql: "SELECT COUNT(*) FROM changes WHERE changesetId = ?",
            arguments: [changesetId]) ?? 0
    }

    /// Sets the decision of each of `paths`, then recomputes the state of the change set, its
    /// `decidedAt` and the run's `changeStatus` (H24). `decidedAt` is set to `at` when no row is
    /// undecided any more (an earlier value stays) and cleared when a row is undecided. Throws
    /// `.notFound` for a missing change set or a path that is not in it; nothing is changed
    /// then, as long as the caller's transaction rolls back. Returns the updated change set.
    @discardableResult
    public func setDecisions(
        changesetId: String, paths: [String], to decision: ChangeDecision, at: EpochMicroseconds
    ) throws -> ChangeSet {
        guard var changeSet = try changeSet(id: changesetId) else {
            throw AviaryError(.notFound, message: "The change set \(changesetId) does not exist.")
        }
        let statement = try makeStatement(
            sql: "UPDATE changes SET decision = ? WHERE changesetId = ? AND path = ?")
        for path in paths {
            try statement.execute(arguments: [decision.rawValue, changesetId, path])
            if changesCount == 0 {
                throw AviaryError(
                    .notFound,
                    message: "The change set \(changesetId) has no change for the path \(path).")
            }
        }
        let present = try String.fetchAll(
            self, sql: "SELECT DISTINCT decision FROM changes WHERE changesetId = ?",
            arguments: [changesetId]
        ).compactMap(ChangeDecision.init(rawValue:))
        changeSet.state = ChangeSetState.derive(decisions: present)
        let undecided = present.contains { $0 == .pending || $0 == .held }
        changeSet.decidedAt = undecided ? nil : (changeSet.decidedAt ?? at)
        try execute(
            sql: "UPDATE changesets SET state = ?, decidedAt = ? WHERE id = ?",
            arguments: [changeSet.state.rawValue, changeSet.decidedAt, changesetId])
        try setRunChangeStatus(
            runId: changeSet.runId, ChangeSetState.runStatus(decisions: present))
        return changeSet
    }

    private func setRunChangeStatus(runId: RunID, _ status: RunChangeStatus) throws {
        try execute(
            sql: "UPDATE runs SET changeStatus = ? WHERE id = ?",
            arguments: [status.rawValue, runId.rawValue])
        if changesCount == 0 {
            throw AviaryError(.notFound, message: "The run \(runId.rawValue) does not exist.")
        }
    }

    // MARK: Applies

    public func insertApply(_ apply: Apply) throws {
        try apply.insert(self)
    }

    public func apply(id: String) throws -> Apply? {
        try Apply.fetchOne(self, key: id)
    }

    /// Sets `undoneAt` (H23). Throws `.notFound` for a missing apply and `.invalidState` for
    /// one that is already undone.
    public func setApplyUndone(id: String, at: EpochMicroseconds) throws {
        guard let current = try apply(id: id) else {
            throw AviaryError(.notFound, message: "The apply \(id) does not exist.")
        }
        guard current.undoneAt == nil else {
            throw AviaryError(.invalidState, message: "The apply \(id) is already undone.")
        }
        try execute(
            sql: "UPDATE applies SET undoneAt = ? WHERE id = ?", arguments: [at, id])
    }

    /// The latest apply of a run that is not undone, or nil.
    public func latestApply(runId: RunID) throws -> Apply? {
        try Apply.fetchOne(
            self,
            sql: """
                SELECT * FROM applies WHERE runId = ? AND undoneAt IS NULL
                ORDER BY ts DESC, id DESC LIMIT 1
                """,
            arguments: [runId.rawValue])
    }
}
