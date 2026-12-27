import AviaryKit
import Foundation
import GRDB

// Queries on the `runs` table. Every function runs in the caller's
// transaction.

extension GRDB.Database {
    public func insertRun(_ run: Run) throws {
        try run.insert(self)
    }

    public func run(id: RunID) throws -> Run? {
        try Run.fetchOne(self, key: id.rawValue)
    }

    /// Moves a run to `state` when the state rules allow it. Throws `.notFound` for a missing run
    /// and `.invalidState` for a move the rule refuses; the stored row stays as it was.
    /// `startedAt` and `endedAt` are written when given; nil leaves the stored value.
    public func updateRunState(
        id: RunID, to state: RunState, startedAt: EpochMicroseconds? = nil,
        endedAt: EpochMicroseconds? = nil
    ) throws {
        guard let current = try run(id: id) else {
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard current.state.canMove(to: state) else {
            throw AviaryError(
                .invalidState,
                message:
                    "The run \(id.rawValue) cannot move from \(current.state.rawValue) to \(state.rawValue)."
            )
        }
        try execute(
            sql: """
                UPDATE runs SET state = ?,
                    startedAt = COALESCE(?, startedAt),
                    endedAt = COALESCE(?, endedAt)
                WHERE id = ?
                """,
            arguments: [state.rawValue, startedAt, endedAt, id.rawValue])
    }

    /// Records the VM of a run. Throws `.notFound` when the run has no row.
    public func setRunVM(id: RunID, vmId: VMID) throws {
        try updateRunColumns(id, "vmId = ?", [vmId.rawValue])
    }

    /// Records how the agent ended.
    public func setRunExit(id: RunID, exitCode: Int, endedAt: EpochMicroseconds) throws {
        try updateRunColumns(id, "exitCode = ?, endedAt = ?", [exitCode, endedAt])
    }

    /// Records the image the run booted.
    public func setRunImage(
        id: RunID, imageId: AnyImageID, version: Int?, digest: String?
    ) throws {
        try updateRunColumns(
            id, "imageId = ?, imageVersion = ?, imageDigest = ?",
            [imageId.rawValue, version, digest])
    }

    /// Sets the title and the pin of a run. `title` nil leaves the title, `.some(nil)`
    /// clears it, `.some(text)` stores `text` as given; `pinned` nil leaves the pin. Throws
    /// `.notFound` for a missing run. The caller has cleaned the title.
    public func setRunLabel(id: RunID, title: String??, pinned: Bool?) throws {
        var assignments: [String] = []
        var values: [(any DatabaseValueConvertible)?] = []
        if let title {
            assignments.append("title = ?")
            values.append(title)
        }
        if let pinned {
            assignments.append("pinned = ?")
            values.append(pinned ? 1 : 0)
        }
        guard !assignments.isEmpty else {
            guard try run(id: id) != nil else {
                throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
            }
            return
        }
        try updateRunColumns(id, assignments.joined(separator: ", "), values)
    }

    /// Records the id of the agent's own session. Throws `.invalidState` for an id
    /// that is not a canonical lowercase UUID, and `.notFound` for a missing run.
    public func setRunAgentSession(id: RunID, sessionId: String) throws {
        guard AgentSessionId.isValid(sessionId) else {
            throw AviaryError(.invalidState, message: "The agent session id is not valid.")
        }
        try updateRunColumns(id, "agentSessionId = ?", [sessionId])
    }

    /// Records a run's measured size. Throws `.notFound` for a missing run.
    public func setRunDiskUse(id: RunID, use: RunDiskUse, measuredAt: EpochMicroseconds) throws {
        try updateRunColumns(
            id, "diskBytes = ?, diskApparentBytes = ?, diskMeasuredAt = ?",
            [use.bytes, use.apparentBytes, measuredAt])
    }

    /// Records a run's measured size only while its `cleanedAt` and `diskMeasuredAt` are still
    /// those in `seen`, compared in the same statement. Returns false, and stores
    /// nothing, when a clean-up or another measure changed either since the walk began. Throws
    /// `.notFound` for a missing run.
    public func setRunDiskUse(
        id: RunID, use: RunDiskUse, measuredAt: EpochMicroseconds,
        ifUnchangedSince seen: RunDiskStamp
    ) throws -> Bool {
        try execute(
            sql: """
                UPDATE runs SET diskBytes = ?, diskApparentBytes = ?, diskMeasuredAt = ?
                WHERE id = ? AND cleanedAt IS ? AND diskMeasuredAt IS ?
                """,
            arguments: [
                use.bytes, use.apparentBytes, measuredAt, id.rawValue, seen.cleanedAt,
                seen.diskMeasuredAt,
            ])
        if changesCount > 0 { return true }
        guard try run(id: id) != nil else {
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        return false
    }

    /// Records that a run's clean-up is done. Throws `.notFound` for a missing run.
    public func setRunCleanedAt(id: RunID, at time: EpochMicroseconds) throws {
        try updateRunColumns(id, "cleanedAt = ?", [time])
    }

    /// Marks a live run to stay up, or takes the mark off. A nil rule keeps
    /// the stored one. Throws `.notFound` for a missing run and `.invalidState` for an ended one.
    public func setRunKeepRunning(id: RunID, on: Bool, rule: RestartRule?) throws {
        guard let current = try run(id: id) else {
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard !current.state.isEnded else {
            throw AviaryError(.invalidState, message: "The run \(id.rawValue) has ended.")
        }
        try updateRunColumns(
            id, "keepRunning = ?, restartRule = COALESCE(?, restartRule)",
            [on ? 1 : 0, rule?.rawValue])
    }

    /// The runs marked to stay up, oldest first. A stop by the person takes the mark off, so
    /// these are the kept runs the person has not ended.
    public func keptRuns() throws -> [Run] {
        try Run.fetchAll(self, sql: "SELECT * FROM runs WHERE keepRunning = 1 ORDER BY id")
    }

    /// Counts one try to bring a kept run back, in the window that began at `windowStart`.
    public func setRunRestarts(id: RunID, count: Int, windowStart: EpochMicroseconds) throws {
        try updateRunColumns(
            id, "restartCount = ?, restartWindowStart = ?", [count, windowStart])
    }

    /// Records that the disk of the run's VM is kept for a restart, or no longer is.
    public func setRunDiskKept(id: RunID, _ kept: Bool) throws {
        try updateRunColumns(id, "vmDiskKept = ?", [kept ? 1 : 0])
    }

    /// Sets one member of `runs.stats` and keeps the others. A run that is not there is not an
    /// error.
    public func setRunStat(id: RunID, _ member: String, _ value: RecordJSON) throws {
        guard let run = try run(id: id) else { return }
        var members: [String: RecordJSON] = [:]
        if case .object(let old)? = run.stats { members = old }
        members[member] = value
        let data = try JSONEncoder().encode(RecordJSON.object(members))
        try updateRunColumns(id, "stats = ?", [String(decoding: data, as: UTF8.self)])
    }

    /// Takes both marks off a run, live or ended. A run that was deleted is not an error.
    public func clearRunKept(id: RunID) throws {
        try execute(
            sql: "UPDATE runs SET keepRunning = 0, vmDiskKept = 0 WHERE id = ?",
            arguments: [id.rawValue])
    }

    /// Moves the mark with its rule and its restart count from `old` to `new`, the run that
    /// continues it. Refused when `old` has no mark any more: the person took it off, or
    /// another run has it. Call it in a write, which is one transaction.
    public func moveRunKept(from old: RunID, to new: RunID) throws {
        guard let source = try run(id: old), source.keepRunning else {
            throw AviaryError(
                .invalidState, message: "The run \(old.rawValue) is no longer kept running.")
        }
        try updateRunColumns(
            new, "keepRunning = 1, restartRule = ?, restartCount = ?, restartWindowStart = ?",
            [source.restartRule, source.restartCount, source.restartWindowStart])
        try updateRunColumns(old, "keepRunning = 0", [])
    }

    /// The stopped VMs that served a run, newest first.
    public func stoppedRunVMs(run: RunID) throws -> [VMID] {
        try VM.fetchAll(
            self,
            sql: """
                SELECT * FROM vms WHERE runId = ? AND kind = 'run' AND state = 'stopped'
                ORDER BY createdAt DESC, id DESC
                """,
            arguments: [run.rawValue]
        ).map(\.id)
    }

    /// True when a run of the same project and agent as `run` was created after it. A run id is a ULID in one canonical spelling, so its text sorts by creation time.
    public func hasNewerRun(than run: Run) throws -> Bool {
        try Bool.fetchOne(
            self,
            sql: """
                SELECT EXISTS (
                    SELECT 1 FROM runs WHERE projectId = ? AND agentId = ? AND id > ?)
                """,
            arguments: [run.projectId, run.agentId, run.id.rawValue]) ?? true
    }

    /// The runs whose `resumeOf` names `id`, oldest first: the next links of its chain of
    /// resumes.
    public func runs(resuming id: RunID) throws -> [Run] {
        try Run.fetchAll(
            self, sql: "SELECT * FROM runs WHERE resumeOf = ? ORDER BY id",
            arguments: [id.rawValue])
    }

    /// Runs that are Queued, Starting, Running or Paused, oldest first.
    public func activeRuns() throws -> [Run] {
        try Run.fetchAll(
            self,
            sql: """
                SELECT * FROM runs WHERE state IN ('queued', 'starting', 'running', 'paused')
                ORDER BY id
                """)
    }

    /// The runs a dead daemon left behind: the same set as `activeRuns`
    /// (a Paused run is recovered like the others).
    public func runsLeftActive() throws -> [Run] { try activeRuns() }

    /// The runs a list shows, newest first. The id is a ULID, so the id order is the time order.
    ///
    /// Only what a list needs is read (T.14): `configOrigins`, the largest column, and `coverage`
    /// are nil, `effectiveConfig` holds only `run.agent.skipPermissions`, and `stats` comes without
    /// `taskResult`, since a task's last message can be 256 KiB. `run(id:)` gives the whole row.
    public func runs(_ filter: RunListRequest) throws -> [Run] {
        // Named one by one: `runs.*` would read every column of the row.
        let columns = try self.columns(in: "runs").map { column in
            switch column.name {
            case "configOrigins", "coverage": "NULL AS \(column.name)"
            case "stats":
                """
                CASE WHEN json_valid(stats) THEN json_remove(stats, '$.taskResult') ELSE stats END
                    AS stats
                """
            case "effectiveConfig":
                // A damaged value stays as it is, so it is reported as everywhere else.
                """
                CASE WHEN json_valid(effectiveConfig) THEN
                    '{"run":{"agent":{"skipPermissions":' || COALESCE(
                        effectiveConfig -> '$.run.agent.skipPermissions', 'null') || '}}}'
                    ELSE effectiveConfig END AS effectiveConfig
                """
            default: column.name.quotedDatabaseIdentifier
            }
        }
        var conditions: [String] = []
        var arguments: StatementArguments = []
        if let projectId = filter.projectId {
            conditions.append("projectId = ?")
            arguments += [projectId]
        }
        if let states = filter.states {
            conditions.append("state IN (\(states.map { _ in "?" }.joined(separator: ", ")))")
            arguments += StatementArguments(states.map(\.rawValue))
        }
        if let keepRunning = filter.keepRunning {
            conditions.append("keepRunning = ?")
            arguments += [keepRunning ? 1 : 0]
        }
        let condition = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        arguments += [filter.limit, filter.offset]
        return try Run.fetchAll(
            self,
            sql: """
                SELECT \(columns.joined(separator: ", ")) FROM runs \(condition)
                ORDER BY id DESC LIMIT ? OFFSET ?
                """, arguments: arguments)
    }

    private func updateRunColumns(
        _ id: RunID, _ assignments: String, _ values: [(any DatabaseValueConvertible)?]
    ) throws {
        try execute(
            sql: "UPDATE runs SET \(assignments) WHERE id = ?",
            arguments: StatementArguments(values + [id.rawValue]))
        if changesCount == 0 {
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
    }
}
