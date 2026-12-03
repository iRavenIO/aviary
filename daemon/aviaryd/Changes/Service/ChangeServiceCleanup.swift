import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// What `cleanUp` did with a run.
public enum RunCleanup: Sendable, Equatable {
    /// The working copy went and the saved copies were trimmed; `cleanedAt` is set.
    case cleaned
    /// Another write holds the project root: the run waits and is tried again on its release.
    case queued
    /// The run is not ready (ruling E88): no change set, an undecided one, or cleaned already.
    case notReady
}

/// What a clean-up keeps, read from the database.
struct CleanupKeep: Sendable {
    /// The `path` of every row of the run's change sets.
    var rowPaths: [String]
    /// The `oldPath` of every renamed row.
    var oldPaths: [String]
    /// The paths of the run's file history.
    var versionPaths: [String]
}

extension ChangeService {
    /// Cleans up an ended run whose Changes are final (rulings E88 to E91): its working copy
    /// goes, and its checkpoint and baseline are trimmed to the files its change sets and its
    /// history name. Then `cleanedAt` is set and the run is measured. The project folder is
    /// never touched.
    ///
    /// The clean-up holds the project root's claim through all file work, like apply, Undo,
    /// discard and delete. It is refused (`invalidState`) for a run that is not over, a run
    /// being deleted, a run with an interrupted apply, an apply in progress or a live listing,
    /// and for a stored path that could leave the folder. A busy root queues the run.
    public func cleanUp(_ run: RunID) async throws(AviaryError) -> RunCleanup {
        guard run.rawValue == RunIDPrefix.prefix + run.ulid.string else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        try refuseStopping()
        try refuseDeleting(run)
        let project: Project?
        do {
            project = try await loadRun(run).1
        } catch  where error.code == .notFound {
            throw error
        } catch {
            // A run whose project row is gone still has its own claim key.
            project = nil
        }
        let key = Self.rootKey(project, run: run)
        guard !busyRoots.contains(key) else {
            cleanupPending.insert(run)
            return .queued
        }
        try claim(key)
        cleaningKeys.insert(key)
        defer { releaseCleanup(key) }
        cleanupPending.remove(run)
        try refuseDeleting(run)
        let folder = data.runFolder(run).path
        guard !activeFolders.contains(where: { $0.hasPrefix(folder + "/") }) else {
            throw AviaryError(
                .invalidState, message: "An apply of this run is in progress. Wait for it to end.")
        }
        try refuseInterrupted(run)
        guard !liveBusy.contains(run) else {
            throw AviaryError(
                .invalidState,
                message: "The run's live changes are being listed. Try again in a moment.")
        }
        guard let keep = try await cleanupKeep(run) else { return .notReady }
        let data = self.data
        do throws(AviaryError) {
            let checkpointKeep = try FolderTrim.keepTree(keep.rowPaths)
            let baselineKeep = try FolderTrim.keepTree(
                keep.rowPaths + keep.oldPaths + keep.versionPaths)
            try await Self.detached {
                try FolderTrim.cleanRunFolder(
                    data: data, run: run, checkpointKeep: checkpointKeep,
                    baselineKeep: baselineKeep)
            }
        } catch {
            // Review L10: a refused path or failed file work is counted, so the start gives up
            // on a run whose clean-up keeps failing. A busy or refused run is not counted.
            _ = await Task.detached { FolderTrim.recordFailure(data: data, run: run) }.value
            throw error
        }
        // Set last: a clean-up cut short before this line is finished at the next start.
        let now = clock()
        try await db(write: true) { try $0.setRunCleanedAt(id: run, at: now) }
        _ = try? await runDiskUse(run)
        return .cleaned
    }

    /// The paths a clean-up keeps, or nil when the run is not ready (ruling E88). Throws
    /// `invalidState` for a run that is not over and `notFound` for an unknown one.
    func cleanupKeep(_ run: RunID) async throws(AviaryError) -> CleanupKeep? {
        try await db { db -> CleanupKeep? in
            guard let row = try db.run(id: run) else { throw Self.unknownRun(run) }
            guard !RunDelete.isLive(row.state.rawValue) else {
                throw AviaryError(
                    .invalidState,
                    message: "The run is not over. It is cleaned up once it ends and its "
                        + "changes are decided.")
            }
            guard row.cleanedAt == nil else { return nil }
            let sets = try db.changeSets(runId: run).filter { !$0.isLive }
            // E88, E89: no change set, or one not decided, keeps the run whole.
            guard !sets.isEmpty, sets.allSatisfy({ $0.decidedAt != nil }) else { return nil }
            var keep = CleanupKeep(rowPaths: [], oldPaths: [], versionPaths: [])
            for set in sets {
                for stored in try Change.fetchAll(
                    db, sql: "SELECT * FROM changes WHERE changesetId = ?", arguments: [set.id])
                {
                    keep.rowPaths.append(stored.path)
                    if let old = stored.oldPath { keep.oldPaths.append(old) }
                }
            }
            keep.versionPaths = try String.fetchAll(
                db, sql: "SELECT DISTINCT path FROM file_versions WHERE runId = ?",
                arguments: [run.rawValue])
            return keep
        }
    }

    /// Tries the queued clean-ups again, oldest run first. A run whose root is still busy is
    /// queued again; a refused one is dropped.
    func retryCleanups() async {
        let runs = cleanupPending.sorted { $0.rawValue < $1.rawValue }
        cleanupPending.removeAll()
        for run in runs {
            _ = try? await cleanUp(run)
        }
    }

    /// The failed clean-ups after which the start no longer tries a run (review L10).
    static let maxCleanupAttempts = 3

    /// Refuses a clean-up or a measure once `stop` began (review M2).
    func refuseStopping() throws(AviaryError) {
        guard !isStopping else {
            throw AviaryError(
                .invalidState,
                message: "Aviary is stopping. The run is cleaned up and measured at the next "
                    + "start.")
        }
    }

    /// The log line of a failed clean-up, at most once per run in this process (review L10).
    func cleanupFailureNote(_ run: RunID, _ error: AviaryError) -> [String] {
        guard cleanupFailuresLogged.insert(run).inserted else { return [] }
        return ["Run \(run.rawValue): the clean-up was not done: \(error.message)"]
    }

    /// Queues the run's clean-up for the release of the claim the caller holds (ruling E92).
    func queueCleanup(_ run: RunID) {
        cleanupPending.insert(run)
    }

    /// For tests: returns once no queued clean-up is running.
    func cleanupsSettled() async {
        while let task = cleanupTask {
            await task.value
            if cleanupTask == task { cleanupTask = nil }
        }
    }

    // MARK: Triggers

    /// The end of a run, once its state has moved (ruling E92): the clean-up when the run is
    /// ready, else the measure of its size. Returns lines for the daemon's log. A run being
    /// deleted is neither cleaned nor measured.
    public func runEnded(run: RunID) async -> [String] {
        // Review M2: nothing starts once the daemon stops or the caller's task is cancelled.
        guard !isStopping, !Task.isCancelled else { return [] }
        var notes: [String] = []
        do {
            if try await cleanUp(run) == .cleaned { return notes }
        } catch {
            notes += cleanupFailureNote(run, error)
        }
        guard !isStopping, !Task.isCancelled else { return notes }
        do {
            _ = try await runDiskUse(run)
        } catch {
            notes.append("Run \(run.rawValue): the size was not measured: \(error.message)")
        }
        return notes
    }

    /// Start (ruling E91): removes what clean-ups cut short left, then cleans up every ready
    /// run that has no `cleanedAt`. Returns lines for the daemon's log.
    public func startCleanup() async -> [String] {
        sweepCleanupLeftovers() + (await cleanUpReadyRuns())
    }

    /// Removes `runs/<id>/.cleanup-workspace` of every run folder, and nothing else. Call it at
    /// the start, before any write can run.
    public func sweepCleanupLeftovers() -> [String] {
        var notes: [String] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: data.runs.path)) ?? []
        for name in names.sorted() {
            guard let run = RunID(rawValue: name),
                run.rawValue == RunIDPrefix.prefix + run.ulid.string
            else { continue }
            do {
                if try FolderTrim.removeLeftover(data: data, run: run) {
                    notes.append("Removed the working copy a clean-up of run \(name) left.")
                }
            } catch {
                notes.append("The clean-up left by run \(name) could not be removed: \(error)")
            }
        }
        return notes
    }

    /// Cleans up every ended run whose change sets are all decided and that has no
    /// `cleanedAt`, so a clean-up cut short is finished. A run whose clean-up failed
    /// `maxCleanupAttempts` times is not tried (review L10). It stops before the next run once
    /// the service stops or the caller's task is cancelled (review M2).
    public func cleanUpReadyRuns() async -> [String] {
        let live = ChangeSet.liveCheckpointN
        let ids: [String]
        do {
            ids = try await db { db in
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT r.id FROM runs r
                        WHERE r.cleanedAt IS NULL
                            AND r.state IN ('completed', 'failed', 'interrupted')
                            AND EXISTS (
                                SELECT 1 FROM changesets c
                                WHERE c.runId = r.id AND c.checkpointN <> ?)
                            AND NOT EXISTS (
                                SELECT 1 FROM changesets c
                                WHERE c.runId = r.id AND c.checkpointN <> ?
                                    AND c.decidedAt IS NULL)
                        ORDER BY r.id
                        """, arguments: [live, live])
            }
        } catch {
            return ["The runs to clean up could not be listed: \(error.message)"]
        }
        var notes: [String] = []
        let data = self.data
        for id in ids {
            guard !isStopping, !Task.isCancelled else { break }
            guard let run = RunID(rawValue: id) else { continue }
            let failed = await Task.detached {
                FolderTrim.failedAttempts(data: data, run: run)
            }.value
            guard failed < Self.maxCleanupAttempts else { continue }
            do {
                if try await cleanUp(run) == .cleaned {
                    notes.append("Cleaned up run \(id).")
                }
            } catch {
                notes += cleanupFailureNote(run, error)
            }
        }
        return notes
    }

    /// Start (ruling E92): measures every ended run that has no size yet. It stops before the
    /// next run once the service stops or the caller's task is cancelled (review M2).
    public func measureUnmeasuredRuns() async -> [String] {
        let ids: [String]
        do {
            ids = try await db { db in
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT id FROM runs WHERE diskMeasuredAt IS NULL
                            AND state IN ('completed', 'failed', 'interrupted')
                        ORDER BY id
                        """)
            }
        } catch {
            return ["The runs to measure could not be listed: \(error.message)"]
        }
        var notes: [String] = []
        for id in ids {
            guard !isStopping, !Task.isCancelled else { break }
            guard let run = RunID(rawValue: id) else { continue }
            do {
                _ = try await runDiskUse(run)
            } catch {
                notes.append("Run \(id): the size was not measured: \(error.message)")
            }
        }
        return notes
    }
}
