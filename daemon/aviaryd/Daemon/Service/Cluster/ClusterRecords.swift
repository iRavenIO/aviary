import AviaryKit
import AviaryRemote
import AviaryStorage
import Foundation
import GRDB

/// Keeps the runs of clusters in a database of their own, with the tables of the local one. So the
/// Timeline, the Network tab and the review of changes read them as they read a local run, and
/// nothing that recovers, seals or cleans up local runs ever meets one.
struct ClusterRecords: ClusterRunStore {
    let database: AviaryDatabase

    /// The member of `stats` that holds the run as `AviaryRemote` keeps it.
    private static let member = "cluster"

    func all() async throws(AviaryError) -> [ClusterRun] {
        try await reading { try $0.placeRuns() }.compactMap(Self.cluster)
    }

    static func cluster(_ row: Run) -> ClusterRun? {
        guard case .object(let stats)? = row.stats, case .string(let text)? = stats[member] else {
            return nil
        }
        return try? JSONDecoder().decode(ClusterRun.self, from: Data(text.utf8))
    }

    func save(_ run: ClusterRun) async throws(AviaryError) {
        let id = try Self.id(run.id)
        try await writing { db in
            // What the review and the disk measure wrote into the row stays.
            var row = try db.run(id: id) ?? Self.row(run, id)
            try Self.write(run, into: &row)
            try db.savePlaceRun(row)
        }
    }

    /// The run as a row, for what only asks a row.
    static func described(_ run: ClusterRun) -> Run {
        var row = row(run, RunID(rawValue: run.id) ?? RunID(generator: ULIDGenerator()))
        try? write(run, into: &row)
        return row
    }

    private static func row(_ run: ClusterRun, _ id: RunID) -> Run {
        let config = (try? JSONDecoder().decode(RecordJSON.self, from: run.config)) ?? .object([:])
        return Run(
            id: id, projectId: run.projectId, agentId: run.agentId, state: run.runState,
            cwd: run.cwd, profile: "cluster",
            filesystemMode: run.folder == nil ? .isolated : .direct, guestUser: .agent,
            networkMode: ClusterSettings(run.settings).mode, effectiveConfig: config)
    }

    private static func write(_ run: ClusterRun, into row: inout Run) throws {
        row.state = run.runState
        row.exitCode = run.exitStatus
        row.startedAt = run.startedAt
        row.endedAt = run.endedAt
        row.title = run.title
        row.pinned = run.pinned
        var stats: [String: RecordJSON] = [:]
        if case .object(let old)? = row.stats { stats = old }
        stats[member] = .string(String(decoding: try JSONEncoder().encode(run), as: UTF8.self))
        if let reason = run.endReason, RunEndReason(rawValue: reason) != nil {
            stats["endReason"] = .string(reason)
        }
        if !run.terminal { stats["start"] = .object(["task": .bool(true), "nobody": .bool(true)]) }
        row.stats = .object(stats)
    }

    func remove(_ id: String) async throws(AviaryError) {
        let id = try Self.id(id)
        try await writing { try $0.deletePlaceRun(id) }
    }

    func append(run: String, number: Int, record: Data) async throws(AviaryError) {
        let id = try Self.id(run)
        try await writing { try $0.appendPlaceRecord(run: id, number: number, record: record) }
    }

    func last(run: String) async throws(AviaryError) -> (number: Int, head: String?) {
        let id = try Self.id(run)
        return try await reading { try $0.placeHead(run: id) }
    }

    /// The project of a run has to be there for the review to find its folder.
    func keep(_ project: Project) async throws(AviaryError) {
        try await writing { db in
            if try db.project(id: project.id) == nil { try db.insertProject(project) }
        }
    }

    private static func id(_ text: String) throws(AviaryError) -> RunID {
        guard let id = RunID(rawValue: text) else {
            throw AviaryError(
                .invalidState, message: "The cluster gave the run a number of another form.")
        }
        return id
    }

    private func reading<T: Sendable>(
        _ body: @escaping @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do { return try await database.read(body) } catch { throw Self.failure(error) }
    }

    private func writing(
        _ body: @escaping @Sendable (GRDB.Database) throws -> Void
    ) async throws(AviaryError) {
        do { try await database.write(body) } catch { throw Self.failure(error) }
    }

    private static func failure(_ error: any Error) -> AviaryError {
        (error as? AviaryError)
            ?? AviaryError(
                .internal, message: "The runs of clusters could not be read or written: \(error)")
    }
}
