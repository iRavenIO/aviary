import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation

/// The final checkpoint of a run and the change set that follows it. Three entry points, each safe to call once per run and never throwing: the run
/// coordinator calls `capture` before it stops the VM, `makeChangeSet` after, and `recover`
/// for a run a restart finds unfinished. What went wrong is recorded and returned as notes;
/// nothing here ends a run or waits without a limit, except the diff, which av-diff bounds.
///
/// The parameters are AviaryKit and Foundation types only, so the coordinator's seam can be
/// met by this type as it is.
public struct FinalCheckpoints: Sendable {
    /// Running VMs are paused below 2 GB, so no clone is made below it either.
    public static let defaultMinimumFreeBytes: UInt64 = 2 << 30

    let folders: CheckpointFolders
    let database: AviaryDatabase
    let helper: DiffHelper
    let pauseVM: @Sendable (VMID) async throws(AviaryError) -> Void
    let stopVM: @Sendable (VMID) async throws(AviaryError) -> Void
    let freeBytes: @Sendable () throws(AviaryError) -> UInt64
    let now: @Sendable () -> EpochMicroseconds
    let sleep: @Sendable (Duration) async throws -> Void
    let log: @Sendable (String) -> Void
    let flushLimit: Duration
    let minimumFreeBytes: UInt64
    /// The live change records of runs with several Direct roots.
    let liveRecords: DirectLiveRegistry

    public init(
        data: DataFolder, database: AviaryDatabase, helper: DiffHelper,
        pauseVM: @escaping @Sendable (VMID) async throws(AviaryError) -> Void,
        stopVM: @escaping @Sendable (VMID) async throws(AviaryError) -> Void,
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        log: @escaping @Sendable (String) -> Void = { _ in },
        flushLimit: Duration = FlushExchange.limit,
        minimumFreeBytes: UInt64 = FinalCheckpoints.defaultMinimumFreeBytes,
        cloneMode: CloneWalk.Mode = .automatic
    ) {
        self.init(
            data: data, database: database, helper: helper, pauseVM: pauseVM, stopVM: stopVM,
            freeBytes: freeBytes, now: now, sleep: sleep, log: log, flushLimit: flushLimit,
            minimumFreeBytes: minimumFreeBytes, cloneMode: cloneMode,
            liveRecords: DirectLiveRegistry())
    }

    init(
        data: DataFolder, database: AviaryDatabase, helper: DiffHelper,
        pauseVM: @escaping @Sendable (VMID) async throws(AviaryError) -> Void,
        stopVM: @escaping @Sendable (VMID) async throws(AviaryError) -> Void,
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        now: @escaping @Sendable () -> EpochMicroseconds,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        log: @escaping @Sendable (String) -> Void,
        flushLimit: Duration, minimumFreeBytes: UInt64, cloneMode: CloneWalk.Mode,
        liveRecords: DirectLiveRegistry
    ) {
        self.liveRecords = liveRecords
        self.folders = CheckpointFolders(data: data, cloneMode: cloneMode)
        self.database = database
        self.helper = helper
        self.pauseVM = pauseVM
        self.stopVM = stopVM
        self.freeBytes = freeBytes
        self.now = now
        self.sleep = sleep
        self.log = log
        self.flushLimit = flushLimit
        self.minimumFreeBytes = minimumFreeBytes
    }

    // MARK: Before the VM stops

    /// `flush`, at most `flushLimit` for `flushed`, pause, clone into
    /// `runs/<run-id>/checkpoints/1/`. The VM is not resumed: the caller stops it next.
    /// `stopped` is true when a Stop ended the run (trigger `stop`), `vmStopped` when the VM
    /// had already stopped, and `cause` an extra reason for an incomplete checkpoint (a
    /// gateway that died). Returns notes for the run's report.
    public func capture(
        run: RunID, vm: VMID, stopped: Bool, vmStopped: Bool, cause: String?,
        guestProtocol: Int?,
        send: @escaping @Sendable (HostControlMessage) async throws(AviaryError) -> Void,
        messages: AsyncStream<GuestControlMessage>
    ) async -> [String] {
        var summary = CheckpointSummary()
        if let cause { summary.incomplete.append(cause) }
        let clock = ContinuousClock()
        if vmStopped {
            summary.incomplete.append("The VM stopped before the checkpoint.")
        } else {
            let start = clock.now
            let port = CheckpointGuestPort(
                protocolNumber: guestProtocol, send: send, messages: messages)
            let line = log
            let outcome = await FlushExchange.run(
                port, limit: flushLimit, sleep: sleep,
                notice: { line("Run \(run.rawValue): \($0)") })
            summary.timings["flush"] = Self.milliseconds(clock.now - start)
            if let reason = outcome.incompleteReason { summary.incomplete.append(reason) }

            let pauseStart = clock.now
            do {
                try await pauseVM(vm)
            } catch {
                summary.incomplete.append("The VM could not be paused: \(error.message)")
                // A VM that cannot be paused is stopped, so the clone sees no writes.
                do {
                    try await stopVM(vm)
                } catch  where error.code == .notFound {
                    // The VM is gone already: nothing writes to the workspace.
                } catch {
                    summary.noChangeSet =
                        "The VM could neither be paused nor stopped: \(error.message)"
                }
            }
            summary.timings["pause"] = Self.milliseconds(clock.now - pauseStart)
        }
        if summary.noChangeSet == nil {
            let parent: URL
            do {
                parent = try folders.data.shareFolder(vm)
            } catch {
                parent = folders.data.runFolder(run)
            }
            await takeClone(run: run, parent: parent, stopped: stopped, &summary)
        }
        await write(summary, run: run)
        logSteps(run, summary)
        return Self.notes(summary)
    }

    /// The checkpoint of a run that was on another machine: its files are in
    /// `runs/<run-id>/workspace/` again, and nothing writes to them any more.
    public func captureReturned(run: RunID) async -> [String] {
        var summary = CheckpointSummary()
        await takeClone(run: run, parent: folders.data.runFolder(run), stopped: false, &summary)
        await write(summary, run: run)
        logSteps(run, summary)
        return Self.notes(summary)
    }

    // MARK: After the VM stops

    /// Runs av-diff over the baseline and the checkpoint and stores the change set, which sets
    /// the run's change status. A run with no checkpoint, or with a change set already,
    /// is left as it is. A diff failure keeps the checkpoint and records the failure.
    public func makeChangeSet(run: RunID) async -> [String] {
        let notes = await makeFinalChangeSet(run: run)
        // Whatever came of it, the run has ended: a live change set must not stay behind as
        // the run's only one. The final set already took its first-seen times.
        await dropLiveChangeSets(run: run)
        return notes
    }

    private func dropLiveChangeSets(run: RunID) async {
        do {
            try await database.write { db in try db.deleteLiveChangeSets(runId: run) }
        } catch {
            log("Run \(run.rawValue): the live changes could not be removed: \(error)")
        }
    }

    private func makeFinalChangeSet(run: RunID) async -> [String] {
        let state: (Checkpoint?, [ChangeSet], CheckpointSummary?, Run?)
        do {
            state = try await database.read { db in
                (
                    try db.checkpoint(runId: run, n: CheckpointFolders.number),
                    try db.changeSets(runId: run),
                    try db.checkpointSummary(runId: run),
                    try db.run(id: run)
                )
            }
        } catch {
            log("Run \(run.rawValue): the checkpoint record could not be read: \(error)")
            return ["The changes could not be listed: the run's records could not be read."]
        }
        // A live change set (a turn's) does not count: the final one replaces it.
        guard let checkpoint = state.0, state.1.allSatisfy(\.isLive) else { return [] }
        var summary = state.2 ?? CheckpointSummary()
        summary.diffFailure = nil
        let settings = CheckpointRunSettings(effectiveConfig: state.3?.effectiveConfig)
        let builder = ChangeSetBuilder(
            exclusions: Exclusions(extraPatterns: settings.exclude),
            protected: ProtectedPaths(extra: settings.protected), vmLocal: settings.vmLocal)
        let clock = ContinuousClock()
        let start = clock.now
        // The change set id. A lower-case UUID, as text (kept as text).
        let id = UUID().uuidString.lowercased()
        do {
            try await builder.make(
                helper: helper, base: folders.data.baseline(run).path,
                head: folders.folder(run).path, database: database, changeSetId: id,
                runId: run, checkpointN: checkpoint.n, incomplete: !checkpoint.complete,
                createdAt: now())
            summary.changeSet = id
            // The final set takes the first-seen times of the live set, which then goes.
            try? await database.write { db in try db.carryLiveFirstSeen(runId: run, into: id) }
        } catch let failure as DiffFailure {
            summary.diffFailure = failure.message
        } catch {
            summary.diffFailure = "The change set could not be stored."
            log("Run \(run.rawValue): the change set could not be stored: \(error)")
        }
        summary.timings["diff"] = Self.milliseconds(clock.now - start)
        await write(summary, run: run)
        log(
            "Run \(run.rawValue): diff \(summary.timings["diff"] ?? 0) ms"
                + (summary.diffFailure.map { ", failed: \($0)" } ?? ""))
        return summary.diffFailure.map { ["The changes could not be listed: \($0)"] } ?? []
    }

    // MARK: Restart

    /// A run a restart found unfinished. A clone a crash cut short is removed; a
    /// whole clone without its record gets one, marked incomplete; a run with no checkpoint
    /// gets one from `runs/<run-id>/workspace/`, marked incomplete; then a checkpoint without
    /// a change set gets its diff. Call it after the workspace was moved out of the VM.
    public func recover(run: RunID) async -> [String] {
        let notes = await recoverRun(run: run)
        await dropLiveChangeSets(run: run)
        return notes
    }

    private func recoverRun(run: RunID) async -> [String] {
        let restarted = "The daemon restarted during the run."
        do {
            try folders.removePartial(run)
        } catch {
            log("Run \(run.rawValue): a half-made checkpoint could not be removed: \(error)")
        }
        let existing: (Checkpoint?, CheckpointSummary?)
        do {
            existing = try await database.read { db in
                (
                    try db.checkpoint(runId: run, n: CheckpointFolders.number),
                    try db.checkpointSummary(runId: run)
                )
            }
        } catch {
            log("Run \(run.rawValue): the checkpoint record could not be read: \(error)")
            return []
        }
        var notes: [String] = []
        if existing.0 == nil {
            var summary = existing.1 ?? CheckpointSummary()
            if !summary.incomplete.contains(restarted) { summary.incomplete.append(restarted) }
            summary.noChangeSet = nil
            if folders.hasWholeClone(run) {
                await insertRow(run: run, stopped: false, &summary)
            } else {
                await takeClone(
                    run: run, parent: folders.data.runFolder(run), stopped: false, &summary)
            }
            await write(summary, run: run)
            notes = Self.notes(summary)
        }
        return notes + (await makeChangeSet(run: run))
    }

    // MARK: Steps

    /// Checks the free space, clones the workspace in `parent`, and records the checkpoint.
    private func takeClone(
        run: RunID, parent: URL, stopped: Bool, _ summary: inout CheckpointSummary
    ) async {
        let free: UInt64
        do {
            free = try freeBytes()
        } catch {
            summary.noChangeSet = "The free disk space could not be read: \(error.message)"
            return
        }
        guard free >= minimumFreeBytes else {
            summary.noChangeSet =
                "Too little free disk space for a checkpoint (\(free / (1 << 20)) MB free)."
            return
        }
        let settings: CheckpointRunSettings
        do {
            let row = try await database.read { db in try db.run(id: run) }
            settings = CheckpointRunSettings(effectiveConfig: row?.effectiveConfig)
        } catch {
            settings = CheckpointRunSettings()
        }
        let clock = ContinuousClock()
        let start = clock.now
        let folders = self.folders
        let result: Result<CloneWalk.Report, any Error> = await Task.detached(
            executorPreference: DiskWork.executor
        ) {
            Result {
                try folders.clone(
                    run: run, parent: parent, name: "workspace", vmLocal: settings.vmLocal)
            }
        }.value
        summary.timings["clone"] = Self.milliseconds(clock.now - start)
        switch result {
        case .success(let report):
            summary.entries = report.files + report.folders + report.links
            await insertRow(run: run, stopped: stopped, &summary)
        case .failure(let error):
            summary.noChangeSet = "The workspace could not be cloned: \(Self.text(of: error))"
        }
    }

    private func insertRow(run: RunID, stopped: Bool, _ summary: inout CheckpointSummary) async {
        let row = Checkpoint(
            runId: run, n: CheckpointFolders.number, ts: now(),
            trigger: stopped ? .stop : .runEnd, complete: summary.incomplete.isEmpty,
            path: folders.folder(run).path)
        do {
            try await database.write { db in try db.insertCheckpoint(row) }
        } catch {
            summary.noChangeSet = "The checkpoint could not be recorded."
            log("Run \(run.rawValue): the checkpoint could not be recorded: \(error)")
        }
    }

    private func write(_ summary: CheckpointSummary, run: RunID) async {
        do {
            try await database.write { db in try db.setCheckpointSummary(summary, runId: run) }
        } catch {
            log("Run \(run.rawValue): the checkpoint summary could not be written: \(error)")
        }
    }

    private func logSteps(_ run: RunID, _ summary: CheckpointSummary) {
        let steps = ["flush", "pause", "clone"].compactMap { step in
            summary.timings[step].map { "\(step) \($0) ms" }
        }
        var line = "Run \(run.rawValue): checkpoint " + steps.joined(separator: ", ")
        if let entries = summary.entries { line += ", \(entries) entries" }
        if !summary.incomplete.isEmpty {
            line += "; incomplete: " + summary.incomplete.joined(separator: " ")
        }
        if let none = summary.noChangeSet { line += "; no change set: " + none }
        log(line)
    }

    static func notes(_ summary: CheckpointSummary) -> [String] {
        var notes: [String] = []
        if let none = summary.noChangeSet {
            notes.append("No change set was made: \(none)")
        } else if !summary.incomplete.isEmpty {
            notes.append(
                "The checkpoint is incomplete; the agent's last writes may be missing. "
                    + summary.incomplete.joined(separator: " "))
        }
        return notes
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
    }

    static func text(of error: any Error) -> String {
        (error as? AviaryError)?.message ?? "\(error)"
    }
}
