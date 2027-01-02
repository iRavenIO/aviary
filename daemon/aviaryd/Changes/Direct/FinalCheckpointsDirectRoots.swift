import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// The live change record and the run-end list of a run with several Direct roots. Neither throws: what went wrong is returned as a note.
extension FinalCheckpoints {
    /// When the run starts: one stream over all `roots`. Returns a note when the roots could
    /// not be watched, nil otherwise.
    public func directRootsStart(run: RunID, roots: [URL]) async -> String? {
        // FSEvents reports real paths, so the record compares against the real path of a root.
        let real = roots.map { DirectLiveRecord.realPath($0.path) }
        let record = DirectLiveRecord(roots: real, source: liveRecords.makeSource())
        guard record.start() else {
            _ = record.finish()
            return "No record of the changes: the shared folders could not be watched."
        }
        liveRecords.add(record, run: run)
        return nil
    }

    /// When the run ends: stops the stream. With `report` it builds the list from the record,
    /// stores it in `runs.stats.direct` (marked no undo), sets the change status and returns
    /// the lines for the summary. Without `report` the record is only dropped.
    public func directRootsEnd(run: RunID, report: Bool) async -> [String] {
        guard let record = liveRecords.take(run: run) else {
            return report ? ["The changes could not be recorded: no record was kept."] : []
        }
        let snapshot = await Task.detached(executorPreference: DiskWork.executor) {
            record.finish()
        }.value
        guard report else { return [] }
        let row: Run?
        do {
            row = try await database.read { db in try db.run(id: run) }
        } catch {
            log("Run \(run.rawValue): the run's record could not be read: \(error)")
            return ["The changed files could not be listed: the run's records could not be read."]
        }
        let settings = CheckpointRunSettings(effectiveConfig: row?.effectiveConfig)
        let protected = ProtectedPaths(extra: DirectChangeList.alwaysFlagged + settings.protected)
        let list = await Task.detached(executorPreference: DiskWork.executor) {
            DirectLiveList.make(from: snapshot, protected: protected)
        }.value
        do {
            try await database.write { db in
                guard let current = try db.run(id: run) else { return }
                var members: [String: RecordJSON] = [:]
                if case .object(let old)? = current.stats { members = old }
                members["direct"] = list.json
                let data = try JSONEncoder().encode(RecordJSON.object(members))
                try db.execute(
                    sql: "UPDATE runs SET stats = ?, changeStatus = ? WHERE id = ?",
                    arguments: [
                        String(decoding: data, as: UTF8.self), list.status.rawValue,
                        run.rawValue,
                    ])
            }
        } catch {
            log("Run \(run.rawValue): the list of changed files could not be stored: \(error)")
        }
        return list.notes
    }
}
