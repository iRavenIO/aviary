import AviaryKit
import Foundation
import GRDB

// What M2 asks of the `runs` table (spec 13.10). Every function runs in the caller's
// transaction.

extension GRDB.Database {
    public func insertRun(_ run: Run) throws {
        try run.insert(self)
    }

    public func run(id: RunID) throws -> Run? {
        try Run.fetchOne(self, key: id.rawValue)
    }

    /// Moves a run to `state` when ruling R12 allows it. Throws `.notFound` for a missing run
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

    /// Records the image the run booted (MC-13).
    public func setRunImage(
        id: RunID, imageId: AnyImageID, version: Int?, digest: String?
    ) throws {
        try updateRunColumns(
            id, "imageId = ?, imageVersion = ?, imageDigest = ?",
            [imageId.rawValue, version, digest])
    }

    /// Sets the title and the pin of a run (ruling E69). `title` nil leaves the title, `.some(nil)`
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

    /// Records the id of the agent's own session (ruling E81). Throws `.invalidState` for an id
    /// that is not a canonical lowercase UUID, and `.notFound` for a missing run.
    public func setRunAgentSession(id: RunID, sessionId: String) throws {
        guard AgentSessionId.isValid(sessionId) else {
            throw AviaryError(.invalidState, message: "The agent session id is not valid.")
        }
        try updateRunColumns(id, "agentSessionId = ?", [sessionId])
    }

    /// Records a run's measured size (ruling E93). Throws `.notFound` for a missing run.
    public func setRunDiskUse(id: RunID, use: RunDiskUse, measuredAt: EpochMicroseconds) throws {
        try updateRunColumns(
            id, "diskBytes = ?, diskApparentBytes = ?, diskMeasuredAt = ?",
            [use.bytes, use.apparentBytes, measuredAt])
    }

    /// Records a run's measured size only while its `cleanedAt` and `diskMeasuredAt` are still
    /// those in `seen`, compared in the same statement (review L2). Returns false, and stores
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

    /// Records that a run's clean-up is done (ruling E90). Throws `.notFound` for a missing run.
    public func setRunCleanedAt(id: RunID, at time: EpochMicroseconds) throws {
        try updateRunColumns(id, "cleanedAt = ?", [time])
    }

    /// True when a run of the same project and agent as `run` was created after it (review
    /// M3). A run id is a ULID in one canonical spelling, so its text sorts by creation time.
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
    /// resumes (owner's rule of 11 December 2026).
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

    /// The runs a dead daemon left behind (ruling R12): the same set as `activeRuns`
    /// (a Paused run is recovered like the others, M2b ruling T12).
    public func runsLeftActive() throws -> [Run] { try activeRuns() }

    /// One page of runs, newest first. The id is a ULID, so the id order is the time order.
    /// Pass the last id of the previous page as `before` to get the next page.
    public func runs(limit: Int, before: RunID? = nil) throws -> [Run] {
        if let before {
            return try Run.fetchAll(
                self, sql: "SELECT * FROM runs WHERE id < ? ORDER BY id DESC LIMIT ?",
                arguments: [before.rawValue, limit])
        }
        return try Run.fetchAll(
            self, sql: "SELECT * FROM runs ORDER BY id DESC LIMIT ?", arguments: [limit])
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
