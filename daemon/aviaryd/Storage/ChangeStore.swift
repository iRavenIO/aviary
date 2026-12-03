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

    // MARK: The live change set of a running run (M5 wave 5)

    /// Replaces the live change set of `runId` with `rows`, in the caller's transaction, and
    /// returns it. The live set compares the run's baseline with its workspace while the run
    /// runs (`ChangeSet.liveCheckpointN`). Nothing is written, and nil is returned, when the
    /// run is not `running` or already has its final change set, so a late refresh cannot
    /// leave a live set behind. The run's `changeStatus` is not touched.
    ///
    /// Each file keeps the time and turn it was first seen changed; a file new in `rows` gets
    /// `at` and `turn`; a file no longer changed is forgotten.
    @discardableResult
    public func replaceLiveChangeSet(
        runId: RunID, id: String, rows: [Change], turn: Int?, at: EpochMicroseconds
    ) throws -> ChangeSet? {
        guard try run(id: runId)?.state == .running else { return nil }
        let sets = try changeSets(runId: runId)
        if sets.contains(where: { !$0.isLive }) { return nil }
        var seen = sets.first(where: \.isLive)?.stats?.firstSeen ?? [:]
        let paths = Set(rows.map(\.path))
        seen = seen.filter { paths.contains($0.key) }
        for row in rows.sorted(by: { $0.path < $1.path }) where seen[row.path] == nil {
            if seen.count >= ChangeSetStats.maxFirstSeen { break }
            seen[row.path] = ChangeFirstSeen(ts: at, turn: turn)
        }
        try deleteLiveChangeSets(runId: runId)
        var stats = ChangeSetStats(counting: rows)
        stats.firstSeen = seen
        var set = ChangeSet(
            id: id, runId: runId, checkpointN: ChangeSet.liveCheckpointN,
            state: ChangeSetState.derive(decisions: rows.map(\.decision)), incomplete: false,
            stats: stats, createdAt: at)
        set.decidedAt = nil
        try set.insert(self)
        for var row in rows {
            row.changesetId = id
            try row.insert(self)
        }
        // E62: the app reloads Changes on this event, so it is written in the same transaction
        // as the set and can never be seen before it.
        var attrs: [String: RecordJSON] = [
            "live": .string("true"), "files": .string("\(rows.count)"),
            "changeSet": .string(id),
        ]
        if let turn { attrs["turn"] = .string("\(turn)") }
        try appendEvent(
            Event(
                runId: runId, id: 0, ts: at, kind: .checkpoint, source: .hostShare, trust: .host,
                summary: "Live changes: \(rows.count) files", status: .ok, attrs: .object(attrs)))
        return set
    }

    /// Removes the live change sets (and their rows) of every run not in `running`, and returns
    /// how many sets went (E63). A daemon that died leaves such sets behind.
    @discardableResult
    public func removeStaleLiveChangeSets(running: Set<RunID>) throws -> Int {
        let rows = try Row.fetchAll(
            self, sql: "SELECT id, runId FROM changesets WHERE checkpointN = ?",
            arguments: [ChangeSet.liveCheckpointN])
        var removed = 0
        for row in rows {
            let id: String = row["id"]
            let owner: String = row["runId"]
            if let run = RunID(rawValue: owner), running.contains(run) { continue }
            try execute(sql: "DELETE FROM changes WHERE changesetId = ?", arguments: [id])
            try execute(sql: "DELETE FROM changesets WHERE id = ?", arguments: [id])
            removed += 1
        }
        return removed
    }

    /// Removes the live change sets of `runId` and their rows.
    public func deleteLiveChangeSets(runId: RunID) throws {
        let ids = try String.fetchAll(
            self, sql: "SELECT id FROM changesets WHERE runId = ? AND checkpointN = ?",
            arguments: [runId.rawValue, ChangeSet.liveCheckpointN])
        for id in ids {
            try execute(sql: "DELETE FROM changes WHERE changesetId = ?", arguments: [id])
            try execute(sql: "DELETE FROM changesets WHERE id = ?", arguments: [id])
        }
    }

    /// The run's final change set `finalId` takes the first-seen times of the live set for the
    /// files it names, then the live set goes. Call it in the transaction that made the final
    /// set, or after it; with no live set it only does nothing.
    public func carryLiveFirstSeen(runId: RunID, into finalId: String) throws {
        guard let live = try changeSets(runId: runId).first(where: \.isLive),
            var final = try changeSet(id: finalId), !final.isLive
        else { return }
        let paths = Set(
            try String.fetchAll(
                self, sql: "SELECT path FROM changes WHERE changesetId = ?", arguments: [finalId]))
        let carried = (live.stats?.firstSeen ?? [:]).filter { paths.contains($0.key) }
        if !carried.isEmpty {
            var stats = final.stats ?? ChangeSetStats()
            stats.firstSeen = carried
            final.stats = stats
            try execute(
                sql: "UPDATE changesets SET stats = ? WHERE id = ?",
                arguments: [try StoredColumn.json(stats), finalId])
        }
        try deleteLiveChangeSets(runId: runId)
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
