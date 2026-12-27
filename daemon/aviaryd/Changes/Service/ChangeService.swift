import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import GRDB

/// The Changes methods of the daemon: it maps a run and a change set to
/// their folders, checks every id the client sends against the database, calls the planner and
/// the engine, and writes each outcome in one database transaction.
///
/// Every request names its run. An id of another run is answered as an unknown one, so a client
/// learns nothing about runs it did not name. A path is only ever the `path` of a row of the
/// run's change set; the folders on the Mac come from the database and the data folder.
///
/// Writes are serialised per project root (device and inode): while an apply, an Undo, a
/// resume or a discard runs on a root, a second one on that root is refused with
/// `invalidState`.
public actor ChangeService {
    let data: DataFolder
    let database: AviaryDatabase
    let helper: DiffHelper?
    let forbidden: [FolderIdentity]
    let clock: @Sendable () -> EpochMicroseconds
    let faults: ApplyFaults
    /// Checks the administrator's authorisation of a delete.
    let deleteAuthorization: any DeleteAuthorizationChecking
    /// Where a failed write of an event is reported. Nil in a test that needs none.
    let eventLoss: EventLossReporter?
    /// The mark of an own long write, opened while a run is deleted.
    let longWrite: LongWriteMark?

    /// The roots with a write in progress.
    var busyRoots: Set<String> = []
    /// The apply folders in use, which never read as interrupted.
    var activeFolders: Set<String> = []
    /// The runs a delete has claimed. A run stays here after its delete, so a write
    /// that read the run before the delete and claims the root after it is still refused. Run
    /// ids are never reused.
    var deletingRuns: Set<RunID> = []
    /// the sources of carries whose new workspace is still being built, by the new
    /// run. Their saved copies are being read, so a delete of them is refused meanwhile.
    var carryBuilds: [RunID: RunID] = [:]
    /// For tests: runs off the actor once a delete holds its claim, before any row goes.
    var deleteHold: (@Sendable () -> Void)?
    /// Takes the removal of a deleted run's folder (`RunDelete.removeLater`). Nil: inline.
    var removeLater: (@Sendable (@escaping @Sendable () throws -> Void) -> Void)?

    public func setRemoveLater(
        _ removeLater: @escaping @Sendable (@escaping @Sendable () throws -> Void) -> Void
    ) {
        self.removeLater = removeLater
    }

    /// For tests: see `deleteHold`.
    func setDeleteHold(_ hold: @escaping @Sendable () -> Void) { deleteHold = hold }

    /// The runs whose clean-up waits for a busy project root. Each release of a
    /// root tries them again.
    var cleanupPending: Set<RunID> = []
    /// The newest retry of the queued clean-ups.
    var cleanupTask: Task<Void, Never>?
    /// The root keys a clean-up holds now, and the writes that wait for it to end.
    var cleaningKeys: Set<String> = []
    var cleanupWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// True once `stop` began: no clean-up or measure starts after it.
    var isStopping = false
    /// The runs whose failed clean-up this process has logged.
    var cleanupFailuresLogged: Set<RunID> = []
    /// For tests: runs off the actor after a measure's walk, before its size is stored.
    var measureHold: (@Sendable () -> Void)?

    /// For tests: see `measureHold`.
    func setMeasureHold(_ hold: @escaping @Sendable () -> Void) { measureHold = hold }

    /// Stops the background clean-ups before the database closes. No clean-up,
    /// measure or queued retry starts after this call, and it returns once the queued retry in
    /// progress has ended. The callers that run their own clean-up tasks cancel and await them.
    public func stop() async {
        isStopping = true
        while let task = cleanupTask {
            task.cancel()
            await task.value
            if cleanupTask == task { cleanupTask = nil }
        }
    }

    /// The runs whose live change set is being made (`refreshLive`).
    var liveBusy: Set<RunID> = []
    /// The least time between the starts of two live refreshes of one run. Turn ends
    /// that come sooner are coalesced into one trailing refresh after the gap.
    public static let defaultLiveGap: Duration = .seconds(10)
    var liveGap: Duration = ChangeService.defaultLiveGap
    var liveLastStart: [RunID: ContinuousClock.Instant] = [:]
    /// A turn end that came too soon or during a refresh: the newest one waits here.
    var livePending: [RunID: Int?] = [:]
    var liveTrailing: Set<RunID> = []
    var liveLog: (@Sendable (String) -> Void)?

    /// Where the lines of a trailing refresh go (the daemon log).
    public func setLiveLog(_ log: @escaping @Sendable (String) -> Void) { liveLog = log }

    /// For tests: the gap between live refreshes.
    func setLiveGap(_ gap: Duration) { liveGap = gap }

    /// The agent's turns, for an apply during a run. The daemon's turn signals
    /// and the run's terminal share this gate.
    public nonisolated let applyGate: LiveApplyGate
    /// Closed while an apply, an Undo or a Finish writes a run's project
    /// or baseline, so the run's Mac sync writes nothing meanwhile. The run's watcher shares it.
    public nonisolated let macSyncGate: MacSyncGate
    /// The turn each run's live change set was made at, when the turn had a number. Kept in
    /// memory only: after a restart no live set is applicable until the next turn end.
    var liveTurns: [RunID: Int] = [:]
    /// The runs with an apply of their live set in progress; a live refresh waits for it.
    var liveApplying: Set<RunID> = []

    public init(
        data: DataFolder, database: AviaryDatabase, helper: DiffHelper?,
        forbidden: [FolderIdentity],
        clock: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        applyGate: LiveApplyGate = LiveApplyGate(), macSyncGate: MacSyncGate = MacSyncGate(),
        eventLoss: EventLossReporter? = nil, longWrite: LongWriteMark? = nil
    ) {
        self.init(
            data: data, database: database, helper: helper, forbidden: forbidden, clock: clock,
            faults: ApplyFaults(), applyGate: applyGate, macSyncGate: macSyncGate,
            deleteAuthorization: SystemDeleteAuthorization(), eventLoss: eventLoss,
            longWrite: longWrite)
    }

    /// For tests: `faults` reach the engine.
    init(
        data: DataFolder, database: AviaryDatabase, helper: DiffHelper?,
        forbidden: [FolderIdentity], clock: @escaping @Sendable () -> EpochMicroseconds,
        faults: ApplyFaults, applyGate: LiveApplyGate = LiveApplyGate(),
        macSyncGate: MacSyncGate = MacSyncGate(),
        deleteAuthorization: any DeleteAuthorizationChecking = SystemDeleteAuthorization(),
        eventLoss: EventLossReporter? = nil, longWrite: LongWriteMark? = nil
    ) {
        self.longWrite = longWrite
        self.eventLoss = eventLoss
        self.deleteAuthorization = deleteAuthorization
        self.data = data
        self.database = database
        self.helper = helper
        self.forbidden = forbidden
        self.clock = clock
        self.faults = faults
        self.applyGate = applyGate
        self.macSyncGate = macSyncGate
    }

    /// Closes the run's Mac sync gate; returns once a sync write in progress has
    /// ended. Pair it with `releaseMacSync` on every way out.
    func holdMacSync(_ run: RunID) async {
        let gate = macSyncGate
        await Task.detached { gate.hold(run) }.value
    }

    nonisolated func releaseMacSync(_ run: RunID) { macSyncGate.release(run) }

    /// The identities of folders an apply never writes into: the home folder, `~/.aviary`,
    /// the data folder, the system folders, `/` and `/Volumes` (`ShareRoot.swift`). A folder
    /// that does not exist is left out.
    public static func forbiddenIdentities(_ folders: ForbiddenFolders) -> [FolderIdentity] {
        let paths =
            [folders.homeFolder, folders.configRoot, folders.dataFolder, "/", "/Volumes"]
            + folders.systemFolders
        return paths.compactMap { path in
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return FolderIdentity(st)
        }
    }

    // MARK: Start

    /// Daemon start: lists every interrupted apply, so its change set
    /// offers Finish and Undo, and records each complete apply that has no `applies` row yet.
    /// Then it removes the working copies clean-ups cut short left.
    /// Returns one line per finding for the daemon's log.
    public func start() async -> [String] {
        var notes: [String] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: data.runs.path)) ?? []
        for name in names.sorted() {
            guard let run = RunID(rawValue: name) else { continue }
            let applies = Self.appliesFolder(data, run)
            for folder in ApplyEngine.interruptedApplies(in: applies) {
                notes.append(
                    "Apply \(folder.lastPathComponent) of run \(name) was interrupted. "
                        + "Its change set offers Finish and Undo.")
            }
            let found: [UnrecordedApply]
            do {
                found = try await database.read { db in
                    ApplyEngine.unrecordedApplies(in: applies) { try db.apply(id: $0) != nil }
                }
            } catch {
                notes.append("The applies of run \(name) could not be checked: \(error)")
                continue
            }
            for item in found {
                switch item.update {
                case .success(let update):
                    do {
                        try await database.write { try $0.recordApply(update) }
                        notes.append(
                            "Recorded apply \(update.applyId) of run \(name), which a stop "
                                + "had left unrecorded.")
                    } catch {
                        notes.append("Apply \(update.applyId) could not be recorded: \(error)")
                    }
                case .failure(let error):
                    notes.append(
                        "Apply \(item.folder.lastPathComponent) of run \(name) could not be "
                            + "read: \(error.description)")
                }
            }
        }
        // The working copies clean-ups cut short left. The trims are finished by
        // `cleanUpReadyRuns`, which may run after the start.
        notes += sweepCleanupLeftovers()
        return notes
    }

    // MARK: Reading

    public func changeSets(run: RunID) async throws(AviaryError) -> [ChangeSetSummary] {
        let read = try await db { db -> ([ChangeSet], [Int], Apply?, RunID?)? in
            guard try db.run(id: run) != nil else { return nil }
            let sets = try db.changeSets(runId: run).map { try Self.carriedIncomplete($0, db) }
            return (
                sets, try sets.map { try db.changeCount(changesetId: $0.id) },
                try db.latestApply(runId: run), try db.carriedInto(runId: run)
            )
        }
        guard let (sets, counts, latest, carried) = read else { throw Self.unknownRun(run) }
        let interrupted = interruptedApplies(run)
        return zip(sets, counts).map {
            Self.carriedDecorated(
                liveDecorated(
                    Self.summary($0, total: $1, interrupted: interrupted, latest: latest),
                    run: run), into: carried)
        }
    }

    public func changeSet(_ request: ChangeSetRequest) async throws(AviaryError) -> ChangeSetPage {
        let run = try Self.runID(request.runId)
        guard (1...ChangeSetRequest.maxLimit).contains(request.limit) else {
            throw AviaryError(
                .invalidState,
                message: "A page holds 1 to \(ChangeSetRequest.maxLimit) changes.")
        }
        let id = request.changeSetId
        let limit = request.limit
        let after = request.after
        let read = try await db { db -> (ChangeSet, Int, [Change], Apply?, RunID?)? in
            guard let stored = try db.changeSet(id: id), stored.runId == run else { return nil }
            let set = try Self.carriedIncomplete(stored, db)
            return (
                set, try db.changeCount(changesetId: id),
                try db.changes(changesetId: id, after: after, limit: limit + 1),
                try db.latestApply(runId: run), try db.carriedInto(runId: run)
            )
        }
        guard let (set, total, fetched, latest, carried) = read else {
            throw Self.unknownChangeSet()
        }
        let rows = Array(fetched.prefix(limit))
        return ChangeSetPage(
            summary: Self.carriedDecorated(
                liveDecorated(
                    Self.summary(
                        set, total: total, interrupted: interruptedApplies(run), latest: latest),
                    run: run), into: carried),
            rows: rows.map {
                ChangeRow(change: $0, firstSeen: set.stats?.firstSeen?[$0.path])
            },
            nextAfter: fetched.count > limit ? rows.last?.path : nil)
    }

    /// The text diff of one row of the run's change set, within av-diff's caps.
    public func fileDiff(_ request: FileDiffRequest) async throws(AviaryError) -> FileDiffReply {
        let run = try Self.runID(request.runId)
        guard
            request.checkpoint == CheckpointFolders.number
                || request.checkpoint == ChangeSet.liveCheckpointN
        else {
            throw AviaryError(
                .invalidState,
                message: "A run has one checkpoint, number 1, and its live workspace, number 0.")
        }
        let path = request.path
        let wanted = request.checkpoint
        if wanted == ChangeSet.liveCheckpointN {
            // The live workspace exists for a running run only.
            let state = try await db { try $0.run(id: run)?.state }
            guard let state else { throw Self.unknownRun(run) }
            guard state == .running else {
                throw AviaryError(.invalidState, message: "The run is not running.")
            }
        }
        let read = try await db { db -> (Bool, Change?) in
            guard try db.run(id: run) != nil else { return (false, nil) }
            for set in try db.changeSets(runId: run).reversed()
            where set.checkpointN == wanted {
                if let row = try Self.row(db, changeSet: set.id, path: path) {
                    return (true, row)
                }
            }
            return (true, nil)
        }
        guard read.0 else { throw Self.unknownRun(run) }
        guard let row = read.1 else { throw Self.unknownPath() }
        // The row's path is checked again as a path inside a root: a stored path that is not
        // UTF-8 (`/base64:`) has no text diff.
        guard (try? RelativePath(row.path)) != nil else {
            throw AviaryError(
                .invalidState, message: "This change has no text diff: its name is not UTF-8.")
        }
        guard let helper else {
            throw AviaryError(.invalidState, message: "Diffs are not available in this build.")
        }
        // The diff of a renamed row compares the same path on both sides, so
        // it shows the agent's file as added; the row names the old path.
        let diff: FileDiff
        do {
            var head = Self.checkpointPath(data, run)
            if wanted == ChangeSet.liveCheckpointN {
                // The live head is the VM's share workspace; a run that has no VM has none.
                let vm = try await db { try $0.run(id: run)?.vmId }
                guard let vm, let live = Self.liveHead(data, vm) else {
                    throw AviaryError(.invalidState, message: "The run has no live workspace.")
                }
                head = live
            }
            diff = try await helper.file(
                base: data.baseline(run).path, head: head, path: row.path)
        } catch let failure as DiffFailure {
            throw AviaryError(.internal, message: "The diff failed: \(failure.description)")
        } catch {
            throw AviaryError(.internal, message: "The diff failed: \(error)")
        }
        return Self.reply(row.path, diff)
    }

    // MARK: Shared helpers

    /// Runs `body` in a read or write transaction. An `AviaryError` passes through; any other
    /// error becomes `internal`.
    func db<T: Sendable>(
        write: Bool = false, _ body: @escaping @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return write ? try await database.write(body) : try await database.read(body)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The change records could not be used: \(error)")
        }
    }

    static func row(_ db: GRDB.Database, changeSet: String, path: String) throws -> Change? {
        try Change.fetchOne(
            db, sql: "SELECT * FROM changes WHERE changesetId = ? AND path = ?",
            arguments: [changeSet, path])
    }

    static func runID(_ text: String) throws(AviaryError) -> RunID {
        guard let id = RunID(rawValue: text) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        return id
    }

    static func unknownRun(_ run: RunID) -> AviaryError {
        AviaryError(.notFound, message: "The run \(run.rawValue) does not exist.")
    }

    static func unknownChangeSet() -> AviaryError {
        AviaryError(.notFound, message: "This run has no such change set.")
    }

    static func unknownApply() -> AviaryError {
        AviaryError(.notFound, message: "This run has no such apply.")
    }

    static func unknownPath() -> AviaryError {
        AviaryError(.notFound, message: "This run's change set has no change at that path.")
    }
}
