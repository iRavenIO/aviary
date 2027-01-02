import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// The start snapshot and the run-end list of a Direct mount run. Neither throws:
/// what went wrong is returned as a note for the run's summary.
extension FinalCheckpoints {
    /// The setting `run.filesystem.direct.snapshot`; true when missing.
    static func directSnapshotEnabled(_ config: RecordJSON?) -> Bool {
        var node = config
        for key in ["run", "filesystem", "direct", "snapshot"] {
            guard case .object(let members)? = node else { return true }
            node = members[key]
        }
        if case .bool(let value)? = node { return value }
        return true
    }

    /// Before the VM starts: clones the project root into `runs/<run-id>/baseline/`. Returns a
    /// note when the snapshot was skipped, saying why; nil when it was taken or switched off.
    public func directSnapshot(run: RunID, projectRoot: URL, limit: Int64) async -> String? {
        let row: Run?
        do {
            row = try await database.read { db in try db.run(id: run) }
        } catch {
            return "Direct mount: no start snapshot (the run's record could not be read)."
        }
        guard Self.directSnapshotEnabled(row?.effectiveConfig) else { return nil }
        let data = folders.data
        let outcome = await Task.detached(executorPreference: DiskWork.executor) {
            DirectSnapshot.take(
                project: projectRoot.path, destination: data.baseline(run),
                dataRoot: data.root, limit: limit)
        }.value
        switch outcome {
        case .taken:
            try? await database.write { db in
                try db.execute(
                    sql: "UPDATE runs SET snapshotTaken = 1 WHERE id = ?",
                    arguments: [run.rawValue])
            }
            return nil
        case .skipped(let why):
            return "Direct mount: no start snapshot, \(why)."
        }
    }

    /// After the VM stopped: lists what changed since the snapshot, stores the list in
    /// `runs.stats.direct`, sets the change status and returns the lines for the summary.
    public func directEnd(run: RunID, projectRoot: URL) async -> [String] {
        let row: Run?
        do {
            row = try await database.read { db in try db.run(id: run) }
        } catch {
            log("Run \(run.rawValue): the run's record could not be read: \(error)")
            return ["The changed files could not be listed: the run's records could not be read."]
        }
        let list = await makeDirectList(run: run, row: row, projectRoot: projectRoot)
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

    private func makeDirectList(
        run: RunID, row: Run?, projectRoot: URL
    ) async -> DirectChangeList {
        guard row?.snapshotTaken == true else {
            return DirectChangeList(
                snapshot: false, changes: [], note: DirectChangeList.noSnapshotNote)
        }
        let settings = CheckpointRunSettings(effectiveConfig: row?.effectiveConfig)
        let protected = ProtectedPaths(
            extra: DirectChangeList.alwaysFlagged + settings.protected)
        let base = folders.data.baseline(run).path
        var changes: [DirectChange] = []
        do {
            let out = try await helper.tree(
                base: base, head: projectRoot.path,
                start: DiffStart(exclude: [], vmLocal: [], aviaryFiles: []))
            for record in out.changes {
                let path = record.path.storedKey
                changes.append(
                    DirectChange(
                        kind: record.kind.rawValue, path: path,
                        flagged: protected.matches(path)))
            }
        } catch let failure as DiffFailure {
            return DirectChangeList(
                snapshot: true, changes: [],
                note: "The changed files could not be listed: \(failure.message)")
        } catch {
            return DirectChangeList(
                snapshot: true, changes: [], note: "The changed files could not be listed.")
        }
        let git = await Task.detached(executorPreference: DiskWork.executor) {
            GitSensitiveCompare.changes(base: base, head: projectRoot.path)
        }.value
        for item in git {
            changes.append(DirectChange(kind: item.kind, path: item.path, flagged: true))
        }
        changes.sort { $0.path < $1.path }
        return DirectChangeList(snapshot: true, changes: changes, note: nil)
    }
}
