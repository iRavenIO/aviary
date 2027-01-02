import AviaryChanges
import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Darwin
import Foundation
import GRDB
import Synchronization

// The live conformances of the run coordinator's parts. Every root is a parameter. Nothing here
// asks for the real home folder or the real data folder; the daemon passes them in.

// MARK: Records

/// The `runs` table behind `RunRecords`.
public struct StoredRunRecords: RunRecords {
    private let database: AviaryDatabase
    private let now: @Sendable () -> EpochMicroseconds
    private let heartbeats: RunHeartbeats
    private let seals: SealKeyHolder
    private let eventLoss: EventLossReporter?
    /// The interval of the heartbeats, for the start marker (record contract, section 6.2).
    private let heartbeatSeconds: Int64?
    /// Where the trace of a new run goes; nil when it stays on this Mac.
    private let traceMark: @Sendable (RunID) -> TraceMarkRow?

    /// `now` stamps the lifecycle event of a move that has no time of its own (pause, resume).
    /// `heartbeatInterval` is the time between two heartbeat markers of a running run.
    /// `sealKeys` sign the seals at each run end and with each heartbeat; nil writes
    /// no seal. `sealUnavailable` is why the daemon has no keys; each live run then gets
    /// a `seal unavailable` event. `sealKeyHolder`, when given, replaces both: the daemon's
    /// keys as they load off the start path.
    public init(
        database: AviaryDatabase,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        heartbeatInterval: Duration = .seconds(60),
        sealKeys: SealKeys? = nil, sealUnavailable: String? = nil,
        sealKeyHolder: SealKeyHolder? = nil, eventLoss: EventLossReporter? = nil,
        traceMark: @escaping @Sendable (RunID) -> TraceMarkRow? = { _ in nil }
    ) {
        self.database = database
        self.traceMark = traceMark
        self.now = now
        self.eventLoss = eventLoss
        let seals =
            sealKeyHolder
            ?? SealKeyHolder(
                sealKeys.map { .ready($0) } ?? sealUnavailable.map { .unavailable($0) }
                    ?? .pending)
        self.seals = seals
        self.heartbeats = RunHeartbeats(
            database: database, interval: heartbeatInterval, now: now, seals: seals,
            eventLoss: eventLoss)
        // Whoever writes to a run after its end, its record is sealed with the write.
        database.lateSealer.set(keys: { seals.current }, now: now)
        // An interval outside the range of `log.heartbeatSeconds` is not written.
        // Only a test has one, and the verifier would refuse it.
        let (seconds, rest) = heartbeatInterval.components
        self.heartbeatSeconds =
            rest == 0 && LogVerifier.heartbeatSeconds.contains(seconds) ? seconds : nil
    }

    public func insert(_ run: Run) async throws(AviaryError) {
        let mark = traceMark(run.id)
        try await write {
            try $0.insertRun(run)
            if let mark { try $0.insertTraceMark(mark) }
        }
    }

    public func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?
    ) async throws(AviaryError) {
        try await move(id, to: state, startedAt: startedAt, endedAt: endedAt, actor: nil)
    }

    public func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?, actor: EventActor?
    ) async throws(AviaryError) {
        try await move(
            id, to: state, startedAt: startedAt, endedAt: endedAt, recovered: false, actor: actor)
    }

    public func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?
    ) async throws(AviaryError) {
        try await moveToEnd(id, state, endedAt: endedAt, task: task, actor: nil)
    }

    public func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?,
        actor: EventActor?
    ) async throws(AviaryError) {
        try await move(
            id, to: state, startedAt: nil, endedAt: endedAt, recovered: false, task: task,
            actor: actor)
    }

    public func moveRecovered(_ id: RunID, endedAt: EpochMicroseconds) async throws(AviaryError) {
        try await move(id, to: .interrupted, startedAt: nil, endedAt: endedAt, recovered: true)
    }

    /// `recovered`: the start's recovery of a run a crash left live. The `batch`
    /// loss, the move and a lifecycle event with no end marker are one transaction, so the run
    /// is never Interrupted without its loss event and never reads as cleanly ended.
    private func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?, recovered: Bool, task: RunTaskEnd? = nil,
        actor: EventActor? = nil
    ) async throws(AviaryError) {
        // The lifecycle event is written in the same transaction as the move, so a
        // move that fails leaves no event and an event never exists without its move.
        let fallback = now()
        let seals = seals
        let lateSealer = database.lateSealer
        let heartbeatSeconds = heartbeatSeconds
        let before: RunState?
        do throws(AviaryError) {
            before = try await write { db in
                let before = try db.run(id: id)?.state
                if recovered {
                    _ = try db.appendCrashLoss(id, now: endedAt ?? fallback)
                    try db.setRunStat(
                        id: id, HeadlessResult.reasonMember,
                        .string(RunEndReason.daemonRestarted.rawValue))
                }
                // Before the lifecycle event, so nothing follows the run's end marker.
                if let task { try db.setTaskEnd(id, task, at: fallback) }
                try db.updateRunState(id: id, to: state, startedAt: startedAt, endedAt: endedAt)
                if var event = try db.lifecycleEvent(
                    id, from: before, to: state, at: endedAt ?? startedAt ?? fallback,
                    marker: !recovered, heartbeatSeconds: heartbeatSeconds)
                {
                    event.actor = actor
                    try db.appendEvent(event)
                }
                // One `run-head` entry when the run ends, in the same transaction.
                if state.isEnd {
                    try InstallLog.appendRunHead(
                        runId: id.rawValue, state: state.rawValue, startedAt: startedAt,
                        endedAt: endedAt ?? fallback, in: db)
                    // A seal over the run's last hash and one over the installation log.
                    let state = seals.current
                    let done = try db.sealHeads(
                        id, keys: state, ts: endedAt ?? fallback, atEnd: true)
                    // Without the keys the end waits for them, and so it does for the
                    // person who confirms an older log.
                    if !done { try lateSealer.waitForKeys(id, in: db) }
                }
                // A run that starts while the keys are missing says so at once.
                if state == .running, case .unavailable(let reason) = seals.current {
                    try db.noteSealUnavailable(
                        runId: id.rawValue, reason: reason, ts: startedAt ?? fallback)
                }
                return before
            }
        } catch {
            Self.log.error(
                "run \(id.rawValue, privacy: .public) move to \(state.rawValue, privacy: .public) failed: \(error.message, privacy: .public)"
            )
            throw error
        }
        Self.log.notice(
            "run \(id.rawValue, privacy: .public) \(before?.rawValue ?? "new", privacy: .public) -> \(state.rawValue, privacy: .public)"
        )
        // The daemon's own timer writes a heartbeat while the run is live, paused
        // included, so a long pause is not a gap.
        if state == .running || state == .paused {
            if before != .running && before != .paused { heartbeats.start(id) }
        } else {
            heartbeats.stop(id)
        }
    }

    private static let log = AviaryLog.logger("runs")

    public func setVM(_ id: RunID, vm: VMID) async throws(AviaryError) {
        try await write { try $0.setRunVM(id: id, vmId: vm) }
    }

    /// Writes one event of `id`. A failure never reaches the caller: it goes to the
    /// reporter (the log health for a storage fault, and a loss `event` of the run), so no
    /// caller can forget it. The error is classified here, before anything turns it into an
    /// `AviaryError`.
    private func writeEvent(
        _ id: RunID, kind: String, _ body: @Sendable (GRDB.Database) throws -> Void
    ) async {
        do {
            try await database.write(body)
        } catch {
            eventLoss?.eventNotWritten(run: id, kind: kind, error: error)
        }
    }

    /// A `lifecycle` event of source `host.vm`, trust `host`, with the attribute `event`
    /// set to `standby` or `wake`, so the trace shows it with the other host events.
    public func recordHostEvent(_ id: RunID, _ event: RunHostEvent) async {
        await recordHostEvent(id, event, actor: nil)
    }

    public func recordHostEvent(
        _ id: RunID, _ event: RunHostEvent, actor: EventActor?
    ) async {
        let time = now()
        await writeEvent(id, kind: "lifecycle") { db in
            try db.appendEvent(
                Event(
                    runId: id, id: 0, ts: time, kind: .lifecycle, source: .hostVM, trust: .host,
                    summary: Event.truncatedSummary(event.summary), status: event.status,
                    attrs: .object(["event": .string(event.name)]), actor: actor))
        }
    }

    /// The lifecycle row of the run's end reads it.
    public func recordTimeLimit(_ id: RunID, minutes: Int) async {
        await writeEvent(id, kind: "lifecycle") { db in
            try db.setRunStat(id: id, RunTimeLimit.member, .int(Int64(minutes)))
        }
    }

    public func recordModelCallLimit(_ id: RunID, calls: Int) async {
        await writeEvent(id, kind: "lifecycle") { db in
            try db.setRunStat(id: id, RunModelCalls.member, .int(Int64(calls)))
        }
    }

    public func recordModelGatewayCeiling(_ id: RunID, of: String) async {
        await writeEvent(id, kind: "lifecycle") { db in
            try db.setRunStat(id: id, RunModelGateway.member, .string(of))
        }
    }

    /// A `browser` event of source `host.vm`, trust `host`, made by `BrowserStep` only, so
    /// it carries the five fixed attributes and nothing else.
    public func recordBrowserStep(_ id: RunID, _ step: BrowserStep) async {
        guard var made = step.event(runId: id, at: now()) else { return }
        // A step of the agent is the guest's word and names no actor.
        if step.actor == .person, made.trust == .host { made.actor = .macUser }
        let event = made
        await writeEvent(id, kind: "browser") { _ = try $0.appendEvent(event) }
    }

    /// A `gap` event of source `host.vm`, trust `host`; `attrs.browser` holds the
    /// reason, which is the daemon's own text.
    public func recordBrowserGap(_ id: RunID, reason: String) async {
        let time = now()
        await writeEvent(id, kind: "gap") { db in
            try db.appendEvent(
                Event(
                    runId: id, id: 0, ts: time, kind: .gap, source: .hostVM, trust: .host,
                    summary: Event.truncatedSummary(reason), status: .ok,
                    attrs: .object(["browser": .string(reason)])))
        }
    }

    /// The notice is a `system` event of source `host.vm`, trust `host`. A notice that
    /// breaks a limit of `MacCopyChange` is refused, never cut, and reported as not written.
    public func recordMacCopyChange(_ id: RunID, _ change: MacCopyChange) async {
        guard change.runId == id.rawValue, let event = change.event(at: now()) else {
            eventLoss?.eventNotWritten(
                run: id, kind: "system",
                error: change.violation
                    ?? AviaryError(.invalidState, message: "The notice names another run."))
            return
        }
        await writeEvent(id, kind: "system") { _ = try $0.appendEvent(event) }
    }

    /// A daemon notice is a `system` event, like the notice of a changed Mac copy; `attrs.note`
    /// names it. Its source and trust are the notice's: `host.vm` and `host` for the daemon's
    /// own, `agent.hook` and `agent` for a mode the agent's hook reported.
    public func recordHostNotice(_ id: RunID, _ notice: RunHostNotice) async {
        let time = now()
        await writeEvent(id, kind: "system") { db in
            try db.appendEvent(
                Event(
                    runId: id, id: 0, ts: time, kind: .system, source: notice.source,
                    trust: notice.trust,
                    summary: Event.truncatedSummary(notice.summary), status: .ok,
                    attrs: .object(["note": .string(notice.note)])))
            // In the same transaction, so a restart never knows less than the trace.
            if let mode = notice.liveMode {
                try db.setRunStat(id: id, KeptRunLimits.modeMember, .string(mode))
            }
        }
    }

    /// A state of a forwarded port is a `system` event of the run. A state that
    /// breaks a limit of `PortForwardState` is refused, never cut, and reported as not written.
    public func recordPortForwardState(_ id: RunID, _ state: PortForwardState) async {
        guard state.runId == id.rawValue, let event = state.event(at: now()) else {
            eventLoss?.eventNotWritten(
                run: id, kind: "system",
                error: state.violation
                    ?? AviaryError(.invalidState, message: "The port state names another run."))
            return
        }
        await writeEvent(id, kind: "system") { _ = try $0.appendEvent(event) }
    }

    public func setImage(_ id: RunID, image: RunImage) async throws(AviaryError) {
        try await write {
            try $0.setRunImage(
                id: id, imageId: image.id, version: image.version, digest: image.digest)
        }
    }

    public func setExit(
        _ id: RunID, code: Int, endedAt: EpochMicroseconds
    ) async throws(AviaryError) {
        try await write { try $0.setRunExit(id: id, exitCode: code, endedAt: endedAt) }
    }

    /// Keeps the other members of `runs.stats`, such as the checkpoint's summary.
    public func setFailure(_ id: RunID, reason: String) async throws(AviaryError) {
        try await write { db in
            var members: [String: RecordJSON] = [:]
            if case .object(let old)? = try db.run(id: id)?.stats { members = old }
            members["failureReason"] = .string(reason)
            let data = try? JSONEncoder().encode(RecordJSON.object(members))
            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            try db.execute(
                sql: "UPDATE runs SET stats = ? WHERE id = ?", arguments: [text, id.rawValue])
        }
    }

    public func setEndReason(_ id: RunID, _ reason: RunEndReason) async throws(AviaryError) {
        try await write {
            try $0.setRunStat(id: id, HeadlessResult.reasonMember, .string(reason.rawValue))
        }
    }

    public func setFailOpen(_ id: RunID) async throws(AviaryError) {
        try await write { db in
            var members: [String: RecordJSON] = [:]
            if case .object(let old)? = try db.run(id: id)?.stats { members = old }
            members["failClosed"] = .bool(false)
            let data = try? JSONEncoder().encode(RecordJSON.object(members))
            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            try db.execute(
                sql: "UPDATE runs SET stats = ? WHERE id = ?", arguments: [text, id.rawValue])
        }
    }

    public func setPolicy(_ id: RunID, _ stamp: PolicyStamp?) async throws(AviaryError) {
        try await write { db in
            var members: [String: RecordJSON] = [:]
            if case .object(let old)? = try db.run(id: id)?.stats { members = old }
            members["policy"] = Self.policyRecord(stamp)
            let data = try? JSONEncoder().encode(RecordJSON.object(members))
            let text = data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            try db.execute(
                sql: "UPDATE runs SET stats = ? WHERE id = ?", arguments: [text, id.rawValue])
            try InstallLog.appendPolicyIfChanged(stamp.map { PolicyLogStamp($0) }, in: db)
        }
    }

    /// The stamp as the start marker carries it: `policy: none`, or the id, version, source and
    /// SHA-384; for the server's document also `fetchedAt`, and with more than one document
    /// `layers` names each. No null, and the numbers are small integers (ADR 0010).
    static func policyRecord(_ stamp: PolicyStamp?) -> RecordJSON {
        guard let stamp else { return .string("none") }
        func named(
            _ id: String, _ version: Int, _ source: PolicySourceKind, _ sha384: String,
            _ fetchedAt: EpochMicroseconds?
        ) -> [String: RecordJSON] {
            var members: [String: RecordJSON] = [
                "id": .string(id), "version": .int(Int64(version)),
                "source": .string(source.rawValue), "sha384": .string(sha384),
            ]
            if let fetchedAt { members["fetchedAt"] = .int(fetchedAt) }
            return members
        }
        var members = named(
            stamp.id, stamp.version, stamp.source, stamp.sha384, stamp.fetchedAt)
        if let layers = stamp.layers {
            members["layers"] = .array(
                layers.map {
                    .object(named($0.id, $0.version, $0.source, $0.sha384, $0.fetchedAt))
                })
        }
        return .object(members)
    }

    public func touchProject(_ id: String, at time: EpochMicroseconds) async throws(AviaryError) {
        try await write { try $0.touchProject(id: id, lastRunAt: time) }
    }

    public func activeRuns() async throws(AviaryError) -> [Run] {
        try await read { try $0.activeRuns() }
    }

    public func storedRun(_ id: RunID) async throws(AviaryError) -> Run? {
        try await read { try $0.run(id: id) }
    }

    public func setAgentSession(_ id: RunID, sessionId: String) async throws(AviaryError) {
        try await write { try $0.setRunAgentSession(id: id, sessionId: sessionId) }
    }

    public func hasNewerRun(than run: Run) async throws(AviaryError) -> Bool {
        try await read { try $0.hasNewerRun(than: run) }
    }

    public func resumes(of id: RunID) async throws(AviaryError) -> [Run] {
        try await read { try $0.runs(resuming: id) }
    }

    public func keptRuns() async throws(AviaryError) -> [Run] {
        try await read { try $0.keptRuns() }
    }

    public func setRestarts(
        _ id: RunID, count: Int, windowStart: EpochMicroseconds
    ) async throws(AviaryError) {
        try await write { try $0.setRunRestarts(id: id, count: count, windowStart: windowStart) }
    }

    public func setDiskKept(_ id: RunID, _ kept: Bool) async throws(AviaryError) {
        try await write { try $0.setRunDiskKept(id: id, kept) }
    }

    public func setLiveMode(_ id: RunID, _ mode: String) async throws(AviaryError) {
        try await write {
            try $0.setRunStat(id: id, KeptRunLimits.modeMember, .string(mode))
        }
    }

    public func setKeepRunning(
        _ id: RunID, on: Bool, rule: RestartRule?
    ) async throws(AviaryError) {
        try await write { try $0.setRunKeepRunning(id: id, on: on, rule: rule) }
    }

    public func clearKept(_ id: RunID) async throws(AviaryError) {
        try await write { try $0.clearRunKept(id: id) }
    }

    public func moveKept(from old: RunID, to new: RunID) async throws(AviaryError) {
        try await write { try $0.moveRunKept(from: old, to: new) }
    }

    public func stoppedVMs(of id: RunID) async throws(AviaryError) -> [VMID] {
        try await read { try $0.stoppedRunVMs(run: id) }
    }

    /// A `system` event of source `host.vm`, trust `host`. A run that has ended is sealed again
    /// by the step every late write comes to (`LateSeals.swift`), so its log still verifies.
    public func recordRestart(_ id: RunID, _ text: String) async {
        let time = now()
        await writeEvent(id, kind: "system") { db in
            guard try db.run(id: id) != nil else { return }
            try db.appendEvent(
                Event(
                    runId: id, id: 0, ts: time, kind: .system, source: .hostVM, trust: .host,
                    summary: Event.truncatedSummary(text), status: .ok,
                    attrs: .object(["note": .string("keep-running")])))
        }
    }

    public func addSiftSums(_ id: RunID, _ sums: [SiftRuleSum]) async throws(AviaryError) {
        try await write { try $0.addSiftSums(runId: id, sums) }
    }

    public func siftSums(_ id: RunID) async throws(AviaryError) -> [SiftRuleSum] {
        try await read { try $0.siftSums(runId: id) }
    }

    private func write<T: Sendable>(
        _ body: @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await database.write(body)
        } catch let error as AviaryError {
            throw error
        } catch {
            // A storage fault is classified before it becomes an AviaryError, so the
            // log health hears of it (a move that fails keeps its behaviour for the caller).
            eventLoss?.writeFault(what: "run records", error: error)
            throw AviaryError(.internal, message: "The run records could not be written: \(error)")
        }
    }

    private func read<T: Sendable>(
        _ body: @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await database.read(body)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The run records could not be read: \(error)")
        }
    }
}

// MARK: Project

extension ProjectCreation: RunProjectResolving {}

// MARK: Workspace

/// A project root held open by `ShareRoot`.
/// The folders of a Direct mount run of several roots, opened by
/// `DirectRoots.open`. `verify()` checks every one again just before the VM's share is made.
struct LiveDirectRootsShare: RunDirectRootsShare {
    let roots: [ShareRoot]

    func verify() throws(AviaryError) {
        for root in roots {
            do {
                try root.verify()
            } catch let error as AviaryError {
                throw error
            } catch {
                throw AviaryError(.shareRefused, message: "\(error)")
            }
        }
    }

    func close() { for root in roots { root.close() } }

    var urls: [URL] { roots.map(\.url) }
}

struct LiveProjectShare: RunProjectShare {
    let root: ShareRoot

    func verify() throws(AviaryError) {
        do {
            try root.verify()
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.shareRefused, message: "\(error)")
        }
    }

    func close() { root.close() }

    var rootURL: URL? { root.url }

    var sensitiveHomeFolder: String? { root.sensitiveHomeFolder }
}

/// The workspace of a run, made by the workspace engine on the real files.
public struct LiveRunWorkspaces: RunWorkspaces {
    private let data: DataFolder
    private let forbidden: ForbiddenFolders
    private let folderProbe: @Sendable (String) throws(AviaryError) -> Void
    /// The run records, read before a run folder is discarded. Nil: not read.
    private let database: AviaryDatabase?

    /// The saved agent state below the data folder.
    public var agentStates: AgentStateStore? { AgentStateStore(storageRoot: data.root.path) }

    /// - Parameters:
    ///   - folderProbe: the check that the daemon can read a project root.
    ///     The default reads the folder's first entries; a test passes a fake.
    public init(
        data: DataFolder, forbidden: ForbiddenFolders,
        folderProbe: (@Sendable (String) throws(AviaryError) -> Void)? = nil,
        database: AviaryDatabase? = nil
    ) {
        self.data = data
        self.forbidden = forbidden
        self.database = database
        if let folderProbe {
            self.folderProbe = folderProbe
        } else {
            let home = forbidden.homeFolder
            @Sendable func probe(_ path: String) throws(AviaryError) {
                try WorkspaceBuilder.probeProjectFolder(path, homeFolder: home)
            }
            self.folderProbe = probe
        }
    }

    /// The folder probe comes first, so a folder macOS or the
    /// file mode denies is refused with `shareRefused` and its own sentence, before a run
    /// record exists, before the workspace is made and before any VM boots.
    public func openProject(path: String) throws(AviaryError) -> any RunProjectShare {
        try folderProbe(path)
        let root = try Self.mapped { try ShareRoot.open(path: path, forbidden: forbidden) }
        let share = LiveProjectShare(root: root)
        do {
            try share.verify()
        } catch {
            root.close()
            throw error
        }
        return share
    }

    /// The roots go through `DirectRoots.open`, so every root has
    /// the rules of a Direct mount root, and all are verified once more before the VM's share.
    public func openDirectRoots(paths: [String]) throws(AviaryError) -> any RunDirectRootsShare {
        let roots = try DirectRoots.open(paths: paths, forbidden: forbidden)
        let share = LiveDirectRootsShare(roots: roots)
        do {
            try share.verify()
        } catch {
            share.close()
            throw error
        }
        return share
    }

    public func scanSecrets(
        project: any RunProjectShare, exclude: [String]
    ) async -> SecretScan.Result {
        guard let live = project as? LiveProjectShare else { return SecretScan.Result() }
        let root = live.root
        return await Task.detached(executorPreference: DiskWork.executor) {
            SecretScan(exclude: exclude).scan(root: root.descriptor)
        }.value
    }

    public func buildWorkspace(
        project: any RunProjectShare, run: RunID, vm: VMID, config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome {
        guard let live = project as? LiveProjectShare else {
            throw AviaryError(.internal, message: "The project root was not opened by Aviary.")
        }
        let data = self.data
        let forbidden = self.forbidden
        let root = live.root
        return try await Self.mappedAsync {
            try await Task.detached(executorPreference: DiskWork.executor) {
                let folder = try data.shareFolder(vm)
                let share = try ShareRoot.open(
                    path: folder.path, forbidden: forbidden, kind: .workspace)
                defer { share.close() }
                let builder = WorkspaceBuilder(
                    data: data, vmLocalNames: config.vmLocalNames, exclude: config.exclude)
                let outcome = try builder.build(project: root, share: share, run: run, vm: vm)
                // The folder this run was made from, for the checks of apply and Undo.
                try RunProjectIdentity.write(
                    FolderIdentity(device: UInt64(root.device), inode: UInt64(root.inode)),
                    data: data, run: run)
                var result = RunWorkspaceOutcome(
                    vmLocalFolders: Self.vmLocalFolders(
                        names: config.vmLocalNames, skipped: outcome.baseline.skippedVMLocal),
                    excludedCount: outcome.excluded.count,
                    gitDataRemoved: outcome.git.gitData == .removed,
                    trackedExcludedWarning: outcome.trackedExcluded.warning)
                result.copiedBytes = outcome.baseline.copied ? outcome.baseline.bytes : 0
                return result
            }.value
        }
    }

    public func buildCarriedWorkspace(
        _ carry: WorkspaceCarry, project: any RunProjectShare, run: RunID, vm: VMID,
        config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome {
        guard let live = project as? LiveProjectShare else {
            throw AviaryError(.internal, message: "The project root was not opened by Aviary.")
        }
        let data = self.data
        let forbidden = self.forbidden
        let root = live.root
        return try await Self.mappedAsync {
            try await Task.detached(executorPreference: DiskWork.executor) {
                // The source's changes were made against the folder it was started on. A
                // folder replaced since is refused, as apply refuses it. An older source
                // has no identity file and is checked against the project's record when opened.
                let current = FolderIdentity(device: UInt64(root.device), inode: UInt64(root.inode))
                let recorded = try RunProjectIdentity.read(data: data, run: carry.source)
                if let recorded, recorded != current {
                    throw AviaryError(
                        .shareRefused,
                        message: "The run \(carry.source.rawValue) can't be resumed with its "
                            + "undecided changes: the project folder was moved or replaced "
                            + "since that run started.")
                }
                let folder = try data.shareFolder(vm)
                let share = try ShareRoot.open(
                    path: folder.path, forbidden: forbidden, kind: .workspace)
                defer { share.close() }
                let builder = WorkspaceBuilder(
                    data: data, vmLocalNames: config.vmLocalNames, exclude: config.exclude)
                let outcome = try builder.buildCarried(
                    carry, project: root, share: share, run: run, vm: vm)
                try RunProjectIdentity.write(recorded ?? current, data: data, run: run)
                var result = RunWorkspaceOutcome(
                    vmLocalFolders: Self.vmLocalFolders(
                        names: config.vmLocalNames, skipped: outcome.baseline.skippedVMLocal),
                    excludedCount: outcome.excluded.count,
                    gitDataRemoved: outcome.git.gitData == .removed,
                    trackedExcludedWarning: outcome.trackedExcluded.warning)
                result.copiedBytes = outcome.baseline.copied ? outcome.baseline.bytes : 0
                return result
            }.value
        }
    }

    public func carryProblem(source: RunID) -> String? {
        if let reason = WorkspaceBuilder.carryProblem(data: data, source: source) {
            return reason
        }
        do {
            _ = try RunProjectIdentity.read(data: data, run: source)
        } catch {
            return "the record of its project folder is damaged"
        }
        return nil
    }

    /// The folders the guest covers with empty VM-local folders: each configured
    /// name at the project's root, which the guest makes when it is absent, then the folders
    /// the walk from the project left out. The walk from the baseline to the workspace finds
    /// none, so its report is not the source. No more than the guest's limit are sent.
    /// Whether the guest accepts the path. One it would refuse is left out, so it cannot fail
    /// the whole run: that folder is then not covered, and a nested one is absent in the share
    /// anyway.
    static func sendable(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= GuestLimits.relativePathBytes
            && path.unicodeScalars.allSatisfy {
                $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value)
            }
    }

    static func vmLocalFolders(names: [String], skipped: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for folder in names + skipped
        where out.count < GuestLimits.vmLocalFolders && sendable(folder)
            && seen.insert(folder).inserted
        {
            out.append(folder)
        }
        return out
    }

    /// The further folders are opened and checked, then closed again.
    public func checkVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String
    ) throws(AviaryError) {
        guard !paths.isEmpty else { return }
        guard let live = project as? LiveProjectShare else {
            throw AviaryError(.internal, message: "The project root was not opened by Aviary.")
        }
        let builder = VolumeBuilder(data: data, forbidden: forbidden)
        let roots = try Self.mapped {
            try builder.open(paths, project: live.root, projectMountPath: mountPath)
        }
        for root in roots { root.close() }
    }

    /// Checks the further folders again and clones them into the share.
    public func buildVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String, run: RunID, vm: VMID,
        config: FrozenRunConfig, copiedBytes: Int64
    ) async throws(AviaryError) -> [RunVolume] {
        guard !paths.isEmpty else { return [] }
        guard let live = project as? LiveProjectShare else {
            throw AviaryError(.internal, message: "The project root was not opened by Aviary.")
        }
        let data = self.data
        let forbidden = self.forbidden
        let root = live.root
        return try await Self.mappedAsync {
            try await Task.detached(executorPreference: DiskWork.executor) {
                let folder = try data.shareFolder(vm)
                // The share holds the workspace that was just built from the scanned
                // project, so it is not scanned again; its identity checks still run.
                let share = try ShareRoot.open(
                    path: folder.path, forbidden: forbidden, kind: .workspace, scan: false)
                defer { share.close() }
                return try VolumeBuilder(
                    data: data, forbidden: forbidden, exclude: config.exclude,
                    minimumFreeBytes: FreeSpace.startMarkBytes
                )
                .build(
                    paths, project: root, projectMountPath: mountPath, share: share, run: run,
                    copiedBytes: copiedBytes)
            }.value
        }
    }

    public func movedWorkspace(run: RunID) -> URL? {
        Self.isRealFolder(data.workspace(run)) ? data.workspace(run) : nil
    }

    public func finishWorkspace(run: RunID, vm: VMID) async throws(AviaryError) -> URL {
        let data = self.data
        // Safe to repeat after a crash: the move happened and the VM's share has nothing left.
        if let moved = movedWorkspace(run: run),
            !((try? data.shareFolder(vm)).map {
                Self.exists($0.appendingPathComponent("workspace"))
            } ?? false)
        {
            return moved
        }
        return try await Self.mappedAsync {
            try await Task.detached(executorPreference: DiskWork.executor) {
                try WorkspaceBuilder(data: data).finish(run: run, vm: vm)
            }.value
        }
    }

    public func discardVolumes(vm: VMID) async throws(AviaryError) {
        let data = self.data
        try Self.mapped {
            let folder = try data.shareFolder(vm).appendingPathComponent(
                ConfigureRun.volumesFolder)
            try DiskOps.deleteFolder(at: folder, inside: data.root)
        }
    }

    /// The project's baseline is `runs/<run-id>/baseline`; a further folder's is its
    /// clone `vms/<vm-id>/share/volumes/<n>`, which the VM sees read-only. Empty when the share
    /// folder has no valid path. The project folder names its workspace, `share/workspace`,
    /// so the watcher can bring Mac changes in; the coordinator clears
    /// it when `run.filesystem.syncFromMac` is off.
    public func macCopyFolders(run: RunID, vm: VMID, projectPath: String, volumes: [RunVolume])
        -> [MacCopyFolder]
    {
        guard let share = try? data.shareFolder(vm) else { return [] }
        var folders = [
            MacCopyFolder(
                mac: projectPath, baseline: data.baseline(run),
                workspace: share.appendingPathComponent("workspace", isDirectory: true))
        ]
        // A further folder is read-only in the VM and is its own copy, so
        // its workspace side is the copy itself (the writer then writes it once).
        for place in VolumeBuilder.placements(of: volumes, share: share) {
            folders.append(
                MacCopyFolder(mac: place.mac, baseline: place.copy, workspace: place.copy))
        }
        return folders
    }

    public func discardVMFolder(_ vm: VMID) async throws(AviaryError) {
        try Self.mapped { try DiskOps.deleteFolder(at: data.vmFolder(vm), inside: data.root) }
    }

    public func discardRunFolder(_ run: RunID) async throws(AviaryError) {
        // Never delete a workspace that was moved out already.
        guard movedWorkspace(run: run) == nil else { return }
        // A cleaned run has no workspace; its checkpoint and its `cleanedAt` show its
        // folder still holds the run's work.
        let checkpoint = data.runFolder(run).appendingPathComponent("checkpoints/1")
        guard !Self.isRealFolder(checkpoint) else { return }
        if let database {
            let cleaned: Bool
            do {
                cleaned = try await database.read { try $0.run(id: run)?.cleanedAt != nil }
            } catch {
                // A folder whose run can't be read is kept, not deleted.
                return
            }
            guard !cleaned else { return }
        }
        try DiskOps.deleteFolder(at: data.runFolder(run), inside: data.root)
    }

    private static func isRealFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func mappedAsync<T>(_ body: () async throws -> T) async throws(AviaryError) -> T
    {
        do {
            return try await body()
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The workspace could not be prepared: \(error)")
        }
    }

    private static func mapped<T>(_ body: () throws -> T) throws(AviaryError) -> T {
        do {
            return try body()
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The workspace could not be prepared: \(error)")
        }
    }
}

// MARK: VM and channels

extension GuestChannels: RunGuestChannels {}

/// The VM manager for run VMs.
/// The watchers of the Mac's copy of the active runs, one per run.
public final class LiveMacCopyWatchers: RunMacCopyWatching, Sendable {
    private let watchers = Mutex<[RunID: MacCopyWatcher]>([:])
    private let timer: any MacCopyTimer
    private let watchFileSystem: Bool
    /// The change service's gate and forbidden folders, also for `takeMacVersion`.
    public let gate: MacSyncGate?
    public let forbidden: [FolderIdentity]

    /// `watchFileSystem: false` is for tests that feed events by hand. `gate` is the change
    /// service's; `forbidden` its forbidden folders.
    public init(
        timer: any MacCopyTimer = SystemMacCopyTimer(), watchFileSystem: Bool = true,
        gate: MacSyncGate? = nil, forbidden: [FolderIdentity] = []
    ) {
        self.timer = timer
        self.watchFileSystem = watchFileSystem
        self.gate = gate
        self.forbidden = forbidden
    }

    public func startWatching(
        run: RunID, folders: [MacCopyFolder], exclude: [String], vmLocalNames: [String],
        send: @escaping @Sendable (MacCopyChange) -> Void
    ) -> String? {
        let watcher = MacCopyWatcher(
            runId: run, folders: folders, exclusions: Exclusions(extraPatterns: exclude),
            vmLocalNames: vmLocalNames, timer: timer, gate: gate, forbidden: forbidden,
            sink: send)
        do {
            try watcher.start(watchFileSystem: watchFileSystem)
        } catch {
            let reason = (error as? AviaryError)?.message ?? "\(error)"
            return "Changes to the Mac's copy of the run's folders are not watched: \(reason)"
        }
        let old = watchers.withLock { $0.updateValue(watcher, forKey: run) }
        old?.stop()
        return nil
    }

    public func stopWatching(run: RunID) {
        watchers.withLock { $0.removeValue(forKey: run) }?.stop()
    }

    /// The watcher of `run`, while it is watched.
    public func watcher(_ run: RunID) -> MacCopyWatcher? {
        watchers.withLock { $0[run] }
    }

    /// The runs being watched now.
    public var watchedRuns: Set<RunID> { watchers.withLock { Set($0.keys) } }
}

public struct LiveRunVMHost: RunVMHost {
    private let manager: VMManager

    public init(manager: VMManager) {
        self.manager = manager
    }

    public func start(_ request: RunVMStart) async throws(AviaryError) -> RunVMHandle {
        // `keepVM` keeps the VM's folder after it stops. The manager would delete the share
        // with it, and the workspace has to move out first. The coordinator deletes the folder
        // itself when it is done.
        var sinks = VMSinks()
        if let waiting = request.waitingForMemory {
            sinks.waitingForMemory = { @Sendable (_: UInt64, _: UInt64) in waiting() }
        }
        let started = try await manager.start(Self.vmRequest(request), sinks: sinks)
        return RunVMHandle(id: started.id, channels: started.channels)
    }

    /// What the VM manager gets for a run's start. Apart from `start`, so a test sees each value.
    static func vmRequest(_ request: RunVMStart) -> VMStartRequest {
        VMStartRequest(
            role: .run, imageId: request.image.id, sourceDisk: request.image.disk,
            rosetta: request.rosetta, cpuCount: request.cpus, memorySize: request.memoryBytes,
            keepVM: true, runId: request.runId, share: request.share,
            directRoot: request.directRoot, directRoots: request.directRoots,
            logExempt: request.failOpen, takeOver: request.takeOver)
    }

    public func checkRosetta() throws(AviaryError) { try manager.checkRosetta() }

    public func stop(_ id: VMID) async throws(AviaryError) -> VMStopReason {
        try await manager.stop(id)
    }

    public func waitUntilStopped(_ id: VMID) async {
        await manager.waitUntilStopped(id)
    }

    public func recoverAfterRestart(
        keeping: Set<RunID>
    ) async throws(AviaryError) -> [VMID] {
        try await manager.recoverAfterRestart(keeping: keeping)
    }

    public func hasStoppedDisk(_ id: VMID) async -> Bool { await manager.hasStoppedDisk(id) }

    public func pauseStandby(_ id: VMID) async throws(AviaryError) {
        try await manager.pauseForStandby(id)
    }

    public func resumeStandby(_ id: VMID) async throws(AviaryError) -> Bool {
        try await manager.resumeFromStandby(id)
    }

    public func pauseSnapshot() async -> VMPauseSnapshot? {
        await manager.pauseSnapshot
    }
}

// MARK: Checkpoints

/// The final checkpoint and its change set.
extension FinalCheckpoints: RunCheckpointing {}

/// The clean-up and the measure at the end of a run.
extension ChangeService: RunCleaning {}
extension ChangeService: RunChangeCarrying {}

/// Makes the daemon's `FinalCheckpoints`, so the daemon target needs no AviaryChanges import.
public enum LiveRunCheckpoints {
    /// The live checkpoints: av-diff from `helpers` under `diff.sb` from `sandboxProfiles`, the VM paused for the reason `checkpoint` and stopped by `manager`, and the
    /// free space of the data folder's volume.
    public static func make(
        data: DataFolder, database: AviaryDatabase, manager: VMManager, helpers: URL,
        sandboxProfiles: URL, freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        log: @escaping @Sendable (String) -> Void
    ) throws(AviaryError) -> any RunCheckpointing {
        let helper: DiffHelper
        do {
            helper = try DiffHelper(
                executable: helpers.appendingPathComponent("av-diff").path,
                profile: sandboxProfiles.appendingPathComponent("diff.sb").path)
        } catch {
            throw AviaryError(
                .internal, message: "av-diff could not be set up: \(error.message)")
        }
        return FinalCheckpoints(
            data: data, database: database, helper: helper,
            pauseVM: { (id: VMID) async throws(AviaryError) in
                try await manager.pauseForCheckpoint(id)
            },
            stopVM: { (id: VMID) async throws(AviaryError) in
                _ = try await manager.stop(id)
            },
            freeBytes: freeBytes, log: log)
    }
}

/// Makes the fan-out of a run and attaches its first terminal. With
/// `runFolder` set, the run's terminal is recorded in that folder.
/// A relay that records the run's terminal. Before the coordinator deletes a run
/// folder it waits here until the recorder has closed its file, so the recorder never creates
/// `terminal.cast` in a folder that is being deleted.
public protocol RunRelayRecording: Sendable {
    /// Returns once the recording's file is closed, after the relay was closed.
    func recordingClosed() async
}

extension TerminalFanOut: RunRelayRecording {}

public struct LiveRunRelays: RunRelayFactory {
    private let bufferLimit: Int
    private let runFolder: (@Sendable (RunID) -> String)?
    private let clock: any TelemetryClock
    private let recordingStopped: (@Sendable (RunID, String) -> Void)?

    /// `recordingStopped` hears why a recording could not open or stopped, once per run; the daemon logs it.
    public init(
        bufferLimit: Int = TerminalFanOut.lagLimit,
        runFolder: (@Sendable (RunID) -> String)? = nil,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        recordingStopped: (@Sendable (RunID, String) -> Void)? = nil
    ) {
        self.recordingStopped = recordingStopped
        self.bufferLimit = bufferLimit
        self.runFolder = runFolder
        self.clock = clock
    }

    public func makeRelay(
        guest: any TerminalGuestLink, handlers: TerminalRelayHandlers, run: RunRelayContext
    ) throws(AviaryError) -> RunTerminal {
        let recording = runFolder.map {
            TerminalRecording(
                runFolderPath: $0(run.runId), columns: run.columns, rows: run.rows, clock: clock)
        }
        let runId = run.runId
        let stopped = recordingStopped
        let handler: (@Sendable (String) -> Void)? =
            stopped == nil ? nil : { @Sendable reason in stopped?(runId, reason) }
        let fanOut = TerminalFanOut(
            guest: guest, handlers: handlers, recording: recording, lagLimit: bufferLimit,
            recordingStopped: handler, standby: run.standby)
        do {
            // The client's handle is the only reference to its end, so the relay sees the
            // client's close.
            return RunTerminal(relay: fanOut, client: try fanOut.attach())
        } catch {
            fanOut.close()
            throw error
        }
    }
}

// MARK: Agent

/// The agent's definition behind `RunAgentCatalog`.
public struct DefinitionAgentCatalog: RunAgentCatalog {
    private let load: @Sendable (String) throws(AviaryError) -> AgentDefinition
    /// Reads a hook set's JSON object by agent id and set (`BaseImageResources.hookSetSettings`).
    private let loadHookSet: (@Sendable (String, String) throws -> Data)?
    /// Reads the built-in rules (`BuiltInRules.load`), at each run start.
    private let loadRules: @Sendable () throws(AviaryError) -> BuiltInRules

    public init(
        load: @escaping @Sendable (String) throws(AviaryError) -> AgentDefinition,
        rules: @escaping @Sendable () throws(AviaryError) -> BuiltInRules,
        hookSet: (@Sendable (String, String) throws -> Data)? = nil
    ) {
        self.load = load
        self.loadRules = rules
        self.loadHookSet = hookSet
    }

    public func hookSet(agentId: String, set: String) throws(AviaryError) -> Data {
        guard let loadHookSet else {
            throw AviaryError(
                .notFound, message: "The hook set \(set) of agent \(agentId) is not there.")
        }
        do {
            return try loadHookSet(agentId, set)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(
                .notFound, message: "The hook set \(set) of agent \(agentId) cannot be read.")
        }
    }

    public func launch(agentId: String) throws(AviaryError) -> RunAgentLaunch {
        let definition = try load(agentId)
        // A definition that names rules starts only with the whole built-in
        // rules file. A file missing or not valid refuses the run, never a run with no rules.
        var undecoded: [String] = []
        var rules: [GatewayRule] = []
        if !definition.rules.isEmpty {
            let table: BuiltInRules
            do {
                table = try loadRules()
            } catch {
                throw AviaryError(
                    .internal,
                    message: "The agent \(definition.name) cannot start. \(error.message)")
            }
            // A definition whose decoder does not match its schema rules is
            // refused here, at run start, before any VM work.
            try AgentRules.checkDecoder(definition, from: table)
            rules = AgentRules.builtIn(definition.rules, from: table)
            undecoded = AgentRules.undecodedHosts(ruleIds: definition.rules, from: table)
        }
        return RunAgentLaunch(
            displayName: definition.name, argv: definition.launchArgv,
            persist: definition.persist,
            credentials: RunAgentCredential.from(definition),
            rules: rules,
            skipPermissionsArgs: definition.launch?.skipPermissionsArgs ?? [],
            resumeArgs: definition.launch?.resumeArgs,
            continueArgs: definition.launch?.continueArgs,
            modelOptions: definition.modelOptions, context: definition.context,
            sessions: definition.sessions,
            // How the agent takes the task text.
            promptArgs: definition.launch?.promptArgs, guidePath: definition.guidePath,
            headless: definition.launch?.headless, files: definition.files,
            hooks: definition.hooks, home: definition.home,
            defaultEnvironment: definition.launch?.environment ?? [:],
            decoder: definition.decoder, undecodedHosts: undecoded)
    }
}

// MARK: Images

/// The automatic base builds that failed, kept in memory until the daemon
/// restarts. A run start does not build an out of date base again for an expectation whose
/// build failed; it uses the base it has. A person's `buildBase` forgets the line's failure.
public final class FailedBaseBuilds: Sendable {
    private let failed = Mutex<Set<String>>([])

    public init() {}

    /// What identifies the build that failed: the line and what it was built for.
    static func key(_ expected: BaseExpectation) -> String {
        [
            expected.agentId, expected.baseDefinition, expected.key ?? "",
            expected.agentVersion, expected.guestVersion,
        ].joined(separator: "|")
    }

    public func record(_ expected: BaseExpectation) {
        _ = failed.withLock { $0.insert(Self.key(expected)) }
    }

    public func contains(_ expected: BaseExpectation) -> Bool {
        failed.withLock { $0.contains(Self.key(expected)) }
    }

    public func forget(agentId: String, baseDefinition: String) {
        let prefix = agentId + "|" + baseDefinition + "|"
        failed.withLock { $0 = $0.filter { !$0.hasPrefix(prefix) } }
    }
}

/// `ImageStore.bootChoice` behind `RunImageSource`.
public struct LiveRunImages: RunImageSource {
    private let store: ImageStore
    private let database: AviaryDatabase
    private let guest: GuestBinary
    private let build:
        @Sendable (String, String, Bool, @escaping @Sendable (String) -> Void)
            async throws(AviaryError) -> Void
    private let now: @Sendable () -> EpochMicroseconds
    private let sleep: @Sendable (Duration) async throws -> Void
    private let pollInterval: Duration
    private let base: RunBaseImages?
    private let failedBases: FailedBaseBuilds
    private let customImages: CustomImageStore?

    /// The base image part of a run start: what the daemon would build now, and
    /// the build of a base, both by agent id and base definition.
    public struct RunBaseImages: Sendable {
        public var expectation: @Sendable (String, String) -> BaseExpectation?
        /// Builds the base: agent id, base definition, the trigger the build records, progress
        /// sink. Returns when the build has ended; throws when it made no version.
        public var build:
            @Sendable (String, String, BuildTrigger, @escaping @Sendable (String) -> Void)
                async throws(AviaryError) -> Void

        public init(
            expectation: @escaping @Sendable (String, String) -> BaseExpectation?,
            build:
                @escaping @Sendable (
                    String, String, BuildTrigger, @escaping @Sendable (String) -> Void
                ) async throws(AviaryError) -> Void
        ) {
            self.expectation = expectation
            self.build = build
        }
    }

    /// - Parameters:
    ///   - build: builds the project's image: project id, agent id, whether to start a build,
    ///     and the progress sink. It returns when the build has ended.
    ///   - base: builds a missing or out of date base before the run chooses its image. Nil
    ///     keeps the earlier behaviour: a missing base fails the run.
    ///   - customImages: the golden images a person prepared by hand.
    ///     Nil: no run uses one.
    public init(
        store: ImageStore, database: AviaryDatabase, guest: GuestBinary,
        build:
            @escaping @Sendable (
                String, String, Bool, @escaping @Sendable (String) -> Void
            ) async throws(AviaryError) -> Void,
        base: RunBaseImages? = nil, failedBases: FailedBaseBuilds = FailedBaseBuilds(),
        customImages: CustomImageStore? = nil,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        pollInterval: Duration = .seconds(2)
    ) {
        self.store = store
        self.database = database
        self.guest = guest
        self.build = build
        self.base = base
        self.failedBases = failedBases
        self.customImages = customImages
        self.now = now
        self.sleep = sleep
        self.pollInterval = pollInterval
    }

    /// The order: the run's golden image tag, the pin, the
    /// stored golden image choice, then the project image or the base. A golden image
    /// made for another folder is skipped; the boot that follows carries that one line.
    public func choose(
        projectId: String, agentId: String, settings values: RunImageSettings
    ) async throws(AviaryError) -> RunImageDecision {
        var note: String?
        if let tag = values.imageTag {
            switch try await customPick(projectId: projectId, agentId: agentId, tag: tag) {
            case .use(let image, let disk): return Self.boot(image, disk: disk)
            case .fail(let message): return .fail(message)
            case .skipped(let line): note = line
            case .none: break
            }
        }
        if let pin = values.pinnedVersion {
            return Self.noted(
                try await pinned(projectId: projectId, agentId: agentId, version: pin), note)
        }
        if values.imageTag == nil {
            switch try await customPick(projectId: projectId, agentId: agentId, tag: nil) {
            case .use(let image, let disk): return Self.boot(image, disk: disk)
            case .fail(let message): return .fail(message)
            case .skipped(let line): note = line
            case .none: break
            }
        }
        switch try await baseNeed(agentId: agentId, settings: values) {
        case .missing:
            // A project image that can boot does not need its base now.
            let plain = try await plainChoice(
                projectId: projectId, agentId: agentId, settings: values)
            if case .boot = plain { return Self.noted(plain, note) }
            // A base whose files are gone is built again like a missing one, and
            // the reason names it, with the command for a person who stops the run.
            let gone = try await goneBase(agentId: agentId, settings: values)
            return .wait(
                startBuild: true,
                reason: gone.map {
                    "building the base image again. " + ImageStore.goneMessage($0)
                } ?? Self.buildingMissingBase)
        case .outOfDate:
            return .wait(startBuild: true, reason: Self.buildingOutOfDateBase)
        case .none:
            break
        }
        return Self.noted(
            try await plainChoice(projectId: projectId, agentId: agentId, settings: values), note)
    }

    /// The golden image a run starts from, with the project's current canonical root for
    /// the path check of 1.7. A project with no row or a root that no longer resolves gets a
    /// path no image records, so its golden images are skipped.
    private func customPick(
        projectId: String, agentId: String, tag: String?
    ) async throws(AviaryError) -> CustomImagePick {
        guard let customImages else {
            if let tag {
                return .fail("No golden image has the tag \(tag) for this project and agent.")
            }
            return .none
        }
        let recorded: Project?
        do {
            recorded = try await database.read { db in try db.project(id: projectId) }
        } catch {
            throw AviaryError(.internal, message: "The project could not be read: \(error)")
        }
        let path = recorded.flatMap { CustomImageStore.canonicalPath($0.path) } ?? ""
        return try await customImages.choose(
            project: CustomImageProject(id: projectId, path: path), agentId: agentId, tag: tag)
    }

    /// The decision to boot a golden image. It has no whole-number version.
    private static func boot(_ image: CustomImage, disk: URL) -> RunImageDecision {
        .boot(
            RunImage(
                id: .custom(image.id), version: nil, digest: image.digest, disk: disk,
                label: bannerLabel(image)),
            warning: nil)
    }

    /// The banner's name of a golden image: its version text and, when it has one, its tag.
    /// The tag passed the tag rule, so it holds no terminal control.
    static func bannerLabel(_ image: CustomImage) -> String {
        var text = "golden image \(image.versionText)"
        if let tag = image.tag { text += " (\(tag))" }
        return text
    }

    /// `decision` with `note` added to the warning of a boot. Other decisions carry their own
    /// message.
    static func noted(_ decision: RunImageDecision, _ note: String?) -> RunImageDecision {
        guard let note, case .boot(let image, let warning) = decision else { return decision }
        return .boot(image, warning: warning.map { "\(note) \($0)" } ?? note)
    }

    /// The trigger a base build that a run start began records, so the build history tells it
    /// from a person's (`manual`).
    // `BuildTrigger` has no case for a run start. A missing base records
    // `base` (the base itself is what is needed); an out of date one records `guestUpdate`, the
    // usual cause, since its key covers the guest binary, the agent version and the definition.
    static func trigger(_ need: BaseNeed) -> BuildTrigger {
        need == .missing ? .base : .guestUpdate
    }

    /// The reasons a Queued run shows while its base builds.
    public static let buildingMissingBase =
        "building the base image, which is missing; this takes 10 to 40 minutes, or longer on a slow network"
    public static let buildingOutOfDateBase =
        "building the base image, which is out of date; this takes 10 to 40 minutes, or longer on a slow network"

    /// The base definition a run of `values` boots from or builds on.
    private static func baseDefinition(_ values: RunImageSettings) -> String {
        values.image?.base ?? EffectiveImage.linuxBase
    }

    /// What the run must do about the base. Always `none` without a base builder.
    private func baseNeed(
        agentId: String, settings values: RunImageSettings
    ) async throws(AviaryError) -> BaseNeed {
        guard let base else { return .none }
        let definition = Self.baseDefinition(values)
        let line = ImageLine.base(baseDefinition: definition, agentId: agentId, guest: .linux)
        let versions: [Image]
        do {
            versions = try await database.read { try $0.images(in: line) }
        } catch {
            throw AviaryError(.internal, message: "The base image could not be read: \(error)")
        }
        let store = store
        let expected = base.expectation(agentId, definition)
        let need = BaseImageCheck.need(
            versions: versions, expected: expected,
            autoRebuild: values.autoRebuild, hasDisk: { store.hasDisk($0) })
        // An out of date base whose automatic build failed is used as it is.
        if need == .outOfDate, let expected, failedBases.contains(expected) { return .none }
        return need
    }

    /// The base the database lists as current and ready while its files are gone. Nil without a
    /// base builder, when there is no such row, and when its disk is in place.
    private func goneBase(
        agentId: String, settings values: RunImageSettings
    ) async throws(AviaryError) -> Image? {
        let line = ImageLine.base(
            baseDefinition: Self.baseDefinition(values), agentId: agentId, guest: .linux)
        let current: Image?
        do {
            current = try await database.read { try $0.currentImage(in: line) }
        } catch {
            throw AviaryError(.internal, message: "The base image could not be read: \(error)")
        }
        guard let current, current.state == .ready, !store.hasDisk(current) else { return nil }
        return current
    }

    /// The choice with the base as it is.
    private func plainChoice(
        projectId: String, agentId: String, settings values: RunImageSettings
    ) async throws(AviaryError) -> RunImageDecision {
        let choice = try await store.bootChoice(
            database: database, projectId: projectId, agentId: agentId, image: values.image,
            guest: guest, maxAgeDays: values.maxAgeDays, now: now())
        switch choice {
        case .boot(let image, let warning):
            guard let id = AnyImageID(rawValue: image.id) else {
                throw AviaryError(.invalidState, message: "\"\(image.id)\" is not an image id.")
            }
            let run = RunImage(
                id: id, version: image.version, digest: image.digest,
                disk: try store.disk(of: image))
            return .boot(run, warning: warning?.message)
        case .waitForBuild:
            return .wait(startBuild: false, reason: "waiting for the image build to finish")
        case .startBuildAndWait:
            return .wait(startBuild: true, reason: "building the image of this project")
        case .fail(let message):
            return .fail(message)
        }
    }

    /// The run's pin names one version of the project's image. It boots only
    /// when that version is Ready and its disk is there; a pin is never replaced silently.
    private func pinned(
        projectId: String, agentId: String, version: Int
    ) async throws(AviaryError) -> RunImageDecision {
        let line = ImageLine.project(projectId: projectId, agentId: agentId, guest: .linux)
        let versions: [Image]
        do {
            versions = try await database.read { try $0.images(in: line) }
        } catch {
            throw AviaryError(.internal, message: "The image versions could not be read: \(error)")
        }
        let found = versions.first { $0.version == version }
        if let found, found.state == .ready, !store.hasDisk(found) {
            // A pin is never replaced silently, so nothing is built here.
            return .fail(
                "The files of image version \(version) of this project (\(found.id)) are gone. "
                    + "Start the run without a version, or build a new one: "
                    + ImageStore.buildCommand(agentId: agentId))
        }
        guard let image = found, image.state == .ready,
            let id = AnyImageID(rawValue: image.id)
        else {
            return .fail("Image version \(version) of this project is not ready.")
        }
        return .boot(
            RunImage(
                id: id, version: image.version, digest: image.digest,
                disk: try store.disk(of: image)),
            warning: nil)
    }

    public func isUsable(_ image: RunImage) async -> Bool {
        if case .custom(let id) = image.id {
            guard let customImages else { return false }
            let row: CustomImage?
            do {
                row = try await database.read { try $0.customImage(id: id) }
            } catch {
                return true
            }
            guard let row, row.state == .ready else { return false }
            return customImages.hasDisk(row)
        }
        let id = image.id.rawValue
        let row: Image?
        do {
            row = try await database.read { try $0.image(id: id) }
        } catch {
            return true
        }
        guard let row, row.state != .deleting else { return false }
        return store.hasDisk(row)
    }

    public func stored(_ id: AnyImageID) async -> RunImage? {
        if case .custom(let custom) = id {
            guard let customImages,
                let row = try? await database.read({ try $0.customImage(id: custom) }),
                row.state == .ready, customImages.hasDisk(row),
                let disk = try? customImages.disk(of: row)
            else { return nil }
            return RunImage(
                id: id, version: nil, digest: row.digest, disk: disk, label: Self.bannerLabel(row))
        }
        let name = id.rawValue
        // A newer version makes this one superseded; its disk still boots.
        guard let row = try? await database.read({ try $0.image(id: name) }),
            row.state != .deleting, store.hasDisk(row), let disk = try? store.disk(of: row)
        else { return nil }
        return RunImage(id: id, version: row.version, digest: row.digest, disk: disk)
    }

    public func buildAndWait(
        projectId: String, agentId: String, settings: RunImageSettings, startBuild: Bool,
        progress: @escaping @Sendable (String) -> Void
    ) async throws(AviaryError) -> RunImage {
        if startBuild {
            let builtBase = try await buildBaseIfNeeded(
                agentId: agentId, settings: settings, progress: progress)
            if !builtBase {
                try await build(projectId, agentId, true, progress)
            } else if case .wait(startBuild: true, reason: _) = try await plainChoice(
                projectId: projectId, agentId: agentId, settings: settings)
            {
                // The project's image is missing too: it is built on the new base.
                try await build(projectId, agentId, true, progress)
            }
        }
        // The base is not judged again here: after one base build the run takes the base there
        // is, so a key that never matches cannot start a build on every poll.
        while true {
            switch try await plainChoice(
                projectId: projectId, agentId: agentId, settings: settings)
            {
            case .boot(let image, _): return image
            case .fail(let message): throw AviaryError(.imageBuildFailed, message: message)
            case .wait:
                do {
                    try await sleep(pollInterval)
                } catch {
                    throw AviaryError(.invalidState, message: "The wait for the image ended.")
                }
            }
        }
    }

    /// Builds the base when it is missing, or out of date with `images.autoRebuild` on, and
    /// waits. True when a base build was asked for. A failed build of an out of date base is
    /// not the run's failure: the run goes on with the version it has, and the progress says
    /// so. A failed build of a missing base fails the run.
    private func buildBaseIfNeeded(
        agentId: String, settings values: RunImageSettings,
        progress: @escaping @Sendable (String) -> Void
    ) async throws(AviaryError) -> Bool {
        guard let base else { return false }
        let need = try await baseNeed(agentId: agentId, settings: values)
        guard need != .none else { return false }
        let definition = Self.baseDefinition(values)
        do {
            try await base.build(agentId, definition, Self.trigger(need), progress)
        } catch {
            // A cancel of the run is the run's end, not a reason to go on.
            if Task.isCancelled { throw error }
            // An out of date base is not built again for the same expectation
            // until the daemon restarts or a person asks. A missing base may be tried again.
            if need == .outOfDate, let expected = base.expectation(agentId, definition) {
                failedBases.record(expected)
            }
            let usableNow = try await baseNeed(
                agentId: agentId,
                settings: RunImageSettings(
                    image: values.image, maxAgeDays: values.maxAgeDays, autoRebuild: false))
            guard usableNow == .none else {
                guard let gone = try await goneBase(agentId: agentId, settings: values) else {
                    throw error
                }
                throw AviaryError(
                    error.code, message: "\(error.message) \(ImageStore.goneMessage(gone))")
            }
            progress(
                "The base image build did not finish, so the run uses the base image it has: "
                    + error.message)
        }
        return true
    }
}

// MARK: Configuration

/// `RunConfigResolver` behind `RunConfigResolving`: the files, the defaults and the
/// run-level overrides of the request, folded, validated and frozen.
public struct LiveRunConfigResolver: RunConfigResolving {
    private let snapshot: @Sendable () -> ConfigSnapshot
    private let resolver: RunConfigResolver
    private let imageSettings: @Sendable (String) async throws(AviaryError) -> RunImageSettings
    private let memoryLimit: UInt64

    /// - Parameters:
    ///   - snapshot: loads the configuration files afresh for each run.
    ///   - imageSettings: the project's image section and `images.maxAgeDays`, from the
    ///     project folder. It is called once, here, so the choice of image is frozen with the
    ///     rest of the configuration.
    ///   - memoryLimit: the largest `vm.memory` a run may ask for. The default is the Mac's
    ///     memory.
    public init(
        snapshot: @escaping @Sendable () -> ConfigSnapshot, resolver: RunConfigResolver,
        imageSettings: @escaping @Sendable (String) async throws(AviaryError) -> RunImageSettings =
            { _ in RunImageSettings() },
        memoryLimit: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        self.snapshot = snapshot
        self.resolver = resolver
        self.imageSettings = imageSettings
        self.memoryLimit = memoryLimit
    }

    public func resolve(
        _ request: StartRunRequest, projectFolder: String
    ) async throws(AviaryError) -> FrozenRunConfig {
        try await resolve(request, projectFolder: projectFolder, pins: [])
    }

    public func resolve(
        _ request: StartRunRequest, projectFolder: String, pins: [KeptRunPin]
    ) async throws(AviaryError) -> FrozenRunConfig {
        let loaded = snapshot()
        let resolved = try resolver.resolve(
            loaded, projectFolder: projectFolder,
            runOverrides: KeptRunPin.apply(
                pins.filter { !$0.isLimit }, to: Self.overrides(request)),
            held: KeptRunPin.apply(pins.filter(\.isLimit), to: nil))
        let config = resolved.config
        let run = config.run
        let profileName = run.vm?.profile ?? "standard"
        let profile = config.tree["vm"]?["profiles"]?[profileName]
        let memory = run.vm?.memory ?? profile?["memory"]?.string
        // What the Mac puts in for a key without a value keeps inside the policy's limit.
        let policy = resolved.policy?.document
        func key(_ names: String...) -> KeyPath { KeyPath(names.map { .key($0) }) }
        func word(_ value: String?, _ path: KeyPath, _ own: String) throws(AviaryError) -> String {
            if let value { return value }
            return try PolicyChoice.word(policy, path, own: own)
        }
        func flag(_ value: Bool?, _ path: KeyPath, _ own: Bool) throws(AviaryError) -> Bool {
            if let value { return value }
            return try PolicyChoice.flag(policy, path, own: own)
        }
        let memoryBytes: UInt64
        if let set = run.vm?.memory {
            memoryBytes = try Self.bytes(of: set, limit: memoryLimit) ?? (8 << 30)
        } else {
            memoryBytes = try PolicyChoice.size(
                policy, key("run", "vm", "memory"),
                own: try Self.bytes(of: memory, limit: memoryLimit) ?? (8 << 30),
                bytes: { [memoryLimit] in (try? Self.bytes(of: $0, limit: memoryLimit)) ?? nil })
        }
        let ownCPUs = profile?["cpus"]?.int ?? 4
        let cpus: Int
        if let set = run.vm?.cpus {
            cpus = set
        } else {
            cpus =
                try PolicyChoice.number(policy, key("run", "vm", "cpus"), want: ownCPUs) ?? ownCPUs
        }
        let networkMode =
            NetworkMode(
                rawValue: try word(
                    run.network?.mode?.rawValue, key("run", "network", "mode"), "allowlist"))
            ?? .allowlist
        var network = run.network ?? ConfigRun.Network()
        if network.mode == nil { network.mode = .init(rawValue: networkMode.rawValue) }
        let hookSet = try word(run.agent?.hookSet, key("run", "agent", "hookSet"), "none")
        var image = try await imageSettings(projectFolder)
        image.pinnedVersion = request.imageVersion ?? image.pinnedVersion
        image.imageTag = request.imageTag?.rawValue ?? image.imageTag
        var frozen = FrozenRunConfig(
            profile: try word(run.profile?.rawValue, key("run", "profile"), "strict"),
            filesystemMode: FilesystemMode(
                rawValue: try word(
                    run.filesystem?.mode?.rawValue, key("run", "filesystem", "mode"), "isolated"))
                ?? .isolated,
            guestUser: GuestUser(
                try word(run.guest?.user, key("run", "guest", "user"), "agent")),
            networkMode: networkMode,
            allowRuleCount: run.network?.allow?.count ?? 0,
            changeApply: ChangeApplyMode(
                rawValue: try word(
                    run.changes?.apply?.rawValue, key("run", "changes", "apply"), "manual"))
                ?? .manual,
            cpus: cpus,
            memoryBytes: memoryBytes,
            environment: run.env ?? [:], agentArguments: run.agent?.args ?? [],
            skipPermissions: try flag(
                run.agent?.skipPermissions, key("run", "agent", "skipPermissions"), false),
            vmLocalNames: run.filesystem?.vmLocal ?? CloneWalk.defaultVMLocalNames,
            exclude: run.security?.exclude ?? [], image: image,
            effectiveConfig: try Self.record(config.canonicalJSON),
            configOrigins: try Self.record(config.originsJSON), configHash: config.configHash,
            network: network,
            agentModel: run.agent?.model, agentEffort: run.agent?.effort,
            volumes: run.filesystem?.volumes ?? [],
            // The meaning pass refused every entry that does not parse; none is left to drop.
            ports: (run.ports ?? []).compactMap(PortChecks.parse).map {
                PortForwardEntry(macPort: $0.macPort, guestPort: $0.guestPort)
            },
            mcpAllow: run.agent?.mcp?.allow,
            agentSignIn: run.agent?.signIn,
            agentHookSet: hookSet == "none" ? nil : hookSet,
            agentEnabled: Self.agentEnabled(config.tree, agentId: request.agentId),
            mcpWays: Self.mcpWays(config.tree),
            notices: loaded.global.notices + (resolved.project?.notices ?? []))
        frozen.syncFromMac = try flag(
            run.filesystem?.syncFromMac, key("run", "filesystem", "syncFromMac"), true)
        // T.7: of the effective tree, so it holds whichever image the run boots.
        frozen.rosetta = config.tree["image"]?["rosetta"]?.bool ?? false
        frozen.keepRunning = try flag(run.keepRunning, key("run", "keepRunning"), false)
        frozen.restartRule = try word(
            run.restart?.rawValue, key("run", "restart"), RestartRule.afterRestart.rawValue)
        if let set = run.maxMinutes {
            frozen.maxMinutes = set
        } else {
            let isTask = request.life == .task
            frozen.maxMinutes = try RunTimeLimit.policyMinutes(policy, isTask: isTask)
        }
        if let set = run.maxModelCalls {
            frozen.maxModelCalls = set
        } else {
            frozen.maxModelCalls = try RunModelCalls.policyCalls(policy)
        }
        frozen.modelGateway = try RunModelGateway.read(run.agent, policy: policy)
        if frozen.maxModelCalls != nil {
            try RunModelCalls.refuseUnread(run.network?.tlsPassthrough ?? [])
        }
        if let level = config.origins["run.context.sift"]?.origin.level, level != .default {
            frozen.contextSift = run.context?.sift
        }
        frozen.policy = resolved.policy
        // The project switch lives in the Project file only.
        frozen.failClosed = Self.failClosed(
            project: resolved.project?.document?.root["failClosed"],
            policy: resolved.policy?.document)
        frozen.agentSubagents = try flag(
            run.agent?.subagents, key("run", "agent", "subagents"), true)
        frozen.agentFold = try word(run.agent?.fold?.rawValue, key("run", "agent", "fold"), "off")
        return frozen
    }

    /// `mcp.servers.<name>.way` of an effective tree. A name that is not a
    /// valid id, or a way this version does not know, is left out, so it stays `off`.
    static func mcpWays(_ tree: ConfigNode) -> [String: McpWay] {
        guard let entries = tree["mcp"]?["servers"]?.entries else { return [:] }
        var out: [String: McpWay] = [:]
        for entry in entries.prefix(McpChecks.maxCount) where McpChecks.isValidName(entry.key) {
            if let text = entry.value["way"]?.string, let way = McpWay(rawValue: text) {
                out[entry.key] = way
            }
        }
        return out
    }

    /// `failClosed` of a run: the policy's forced value wins; a Project value
    /// outside the policy's `allow`, or no Project value, gives way to the policy's default,
    /// then (when refused) its first allowed value; otherwise the Project value, true when
    /// absent.
    static func failClosed(project: ConfigNode?, policy: PolicyDocument?) -> Bool {
        let path = KeyPath(keys: "failClosed")
        if let forced = policy?.force.node(at: path)?.bool { return forced }
        let policyDefault = policy?.defaults.node(at: path)?.bool
        if let project, let rule = policy?.allowRule(for: path), !rule.allows(project) {
            return policyDefault ?? rule.firstAllowed?.bool ?? true
        }
        guard let project else {
            let own = policyDefault ?? true
            guard let rule = policy?.allowRule(for: path),
                !rule.allows(ConfigNode(.bool(own), mark: rule.mark))
            else { return own }
            return rule.firstAllowed?.bool ?? own
        }
        return project.bool != false
    }

    /// `agents.<id>.enabled` of an effective tree. The defaults level
    /// sets it true for every built-in agent; an agent is enabled unless its entry says
    /// `enabled: false`.
    static func agentEnabled(_ tree: ConfigNode, agentId: String) -> Bool {
        tree["agents"]?[agentId]?["enabled"]?.bool != false
    }

    /// `GB` and `GiB` both mean 2^30 bytes here, as `vm.memory`
    /// of the built-in profiles does. The schema allows one optional space before the unit.
    /// A value that is not a size, is zero, overflows or is above `limit` is refused with
    /// `configInvalid`; the arithmetic never traps.
    static func bytes(of size: String?, limit: UInt64) throws(AviaryError) -> UInt64? {
        guard let size else { return nil }
        let text = size.trimmingCharacters(in: .whitespaces).uppercased()
        let units: [(String, UInt64)] = [
            ("GIB", 1 << 30), ("GB", 1 << 30), ("MIB", 1 << 20), ("MB", 1 << 20),
        ]
        for (suffix, unit) in units where text.hasSuffix(suffix) {
            let digits = text.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { break }
            let (product, overflow) = (UInt64(digits) ?? .max).multipliedReportingOverflow(by: unit)
            guard !overflow, product > 0, product <= limit else {
                throw AviaryError(
                    .configInvalid,
                    message: "vm.memory \"\(size)\" is out of range: it must be more than 0 and "
                        + "at most \(limit >> 20) MB on this Mac.")
            }
            return product
        }
        throw AviaryError(
            .configInvalid, message: "vm.memory \"\(size)\" is not a size such as 8GB or 512MB.")
    }

    private static func record(_ json: Data) throws(AviaryError) -> RecordJSON {
        do {
            return try JSONDecoder().decode(RecordJSON.self, from: json)
        } catch {
            throw AviaryError(.internal, message: "The configuration could not be stored: \(error)")
        }
    }

    /// Level 6 of the fold, shaped like the effective tree. Every value carries a
    /// mark that names the request, so the stored origins say it came from the command line.
    static func overrides(_ request: StartRunRequest) -> ConfigNode? {
        let mark = SourceMark(file: "the run request", line: 1, column: 1)
        func node(_ value: ConfigNode.Value) -> ConfigNode { ConfigNode(value, mark: mark) }
        func mapping(_ pairs: [(String, ConfigNode)]) -> ConfigNode? {
            guard !pairs.isEmpty else { return nil }
            return node(
                .mapping(pairs.map { ConfigNode.Entry(key: $0.0, keyMark: mark, value: $0.1) }))
        }
        func section(_ key: String, _ pairs: [(String, ConfigNode?)]) -> (String, ConfigNode?) {
            (key, mapping(pairs.compactMap { pair in pair.1.map { (pair.0, $0) } }))
        }
        // `run.network.allow` takes a mapping per rule (`id`, `host`, optionally `port`), not a
        // string. A request's entry is `host` or `host:port`; its rule gets the id `request-N`.
        func allowEntries(_ items: [String]) -> [ConfigNode] {
            items.enumerated().map { index, item in
                var host = item
                var port: Int?
                if let colon = item.lastIndex(of: ":"),
                    let number = Int(item[item.index(after: colon)...])
                {
                    host = String(item[..<colon])
                    port = number
                }
                var pairs = [
                    ("id", node(.string("request-\(index + 1)"))), ("host", node(.string(host))),
                ]
                if let port { pairs.append(("port", node(.int(port)))) }
                return mapping(pairs) ?? node(.null)
            }
        }
        func list(_ items: [String]?) -> ConfigNode? {
            items.map { node(.sequence($0.map { node(.string($0)) })) }
        }
        let run = section(
            "run",
            [
                ("profile", request.profile.map { node(.string($0)) }),
                // An unknown rule reads as absent.
                ("keepRunning", request.keepRunning.map { node(.bool($0)) }),
                ("restart", request.restartRule.map { node(.string($0.rawValue)) }),
                // The ports of this run replace the project's.
                ("ports", list(request.ports)),
                section(
                    "filesystem",
                    [
                        ("mode", request.filesystemMode.map { node(.string($0.rawValue)) }),
                        // The Run level's list replaces the Project's.
                        (
                            "volumes",
                            request.volumes.map { node(.sequence($0.map { node(.string($0)) })) }
                        ),
                    ]),
                // The model and effort of this run only.
                section(
                    "agent",
                    [
                        ("model", request.model.map { node(.string($0)) }),
                        ("effort", request.effort.map { node(.string($0)) }),
                        // The sign-in way of this run only.
                        ("signIn", request.signIn.map { node(.string($0)) }),
                        // The MCP allowlist of this run replaces the Project's.
                        // An empty list is kept: it means no MCP server.
                        section("mcp", [("allow", list(request.mcpAllow))]),
                    ]),
                section("guest", [("user", request.guestUser.map { node(.string($0.name)) })]),
                section(
                    "network",
                    [
                        ("mode", request.networkMode.map { node(.string($0.rawValue)) }),
                        (
                            "allow",
                            request.allow.map { node(.sequence(allowEntries($0))) }
                        ),
                        // The firewall and the bypass list of
                        // this run. An empty list is kept: it lifts `blockCountries`' default.
                        ("deny", list(request.deny)),
                        ("blockAddresses", list(request.blockAddresses)),
                        ("blockCountries", list(request.blockCountries)),
                        ("tlsPassthrough", list(request.bypass)),
                    ]),
                section(
                    "changes", [("apply", request.changeApply.map { node(.string($0.rawValue)) })]),
                section(
                    "vm",
                    [
                        ("profile", request.vmProfile.map { node(.string($0)) }),
                        ("cpus", request.cpus.map { node(.int($0)) }),
                        ("memory", request.memory.map { node(.string($0)) }),
                    ]),
                section("image", [("version", request.imageVersion.map { node(.int($0)) })]),
            ])
        guard let body = run.1 else { return nil }
        return mapping([("run", body)])
    }
}

// MARK: Network gateways

/// Where the records of a run's VM go: `RecordSink` in the product, a fake in tests.
public protocol RunRecordBinding: Sendable {
    /// - Parameter recordBodies: `run.network.recordBodies` of the run, fixed for the VM's life.
    func bind(vm: VMID, run: RunID, recordBodies: Bool)
    func unbind(vm: VMID) async
}

extension RecordSink: RunRecordBinding {}

/// The running gateway of a VM, as the runs code reaches it. `BuildNetwork` in the product.
public struct RunGatewayAccess: Sendable {
    /// The run CA certificate of the VM's gateway; nil when no gateway runs for it.
    public var certificate: @Sendable (VMID) -> String?
    public var push: @Sendable (VMID, GatewayRule) throws(AviaryError) -> Void
    /// Stops the VM's gateway if it still runs.
    public var stop: @Sendable (VMID) async -> Void
    /// Takes a rule added during the run out of the VM's gateway.
    public var remove: @Sendable (VMID, String) throws(AviaryError) -> Void
    /// The rules and the mode in force in the VM's gateway.
    public var policy: @Sendable (VMID) -> RunGateway.LivePolicy?
    /// Switches the VM's gateway to a mode and returns the mode it had.
    public var setMode: @Sendable (VMID, GatewayMode) throws(AviaryError) -> GatewayMode
    /// Gives the VM's av-injector a new secret for a slot.
    public var answerKey: @Sendable (VMID, UInt64, GatewayKeyAnswer) throws(AviaryError) -> Void = {
        _, _, _ throws(AviaryError) in
        throw AviaryError(.invalidState, message: "The run's network gateway is not running.")
    }
    public var setCredential: @Sendable (VMID, String, Secret) throws(AviaryError) -> Void = {
        _, _, _ throws(AviaryError) in
        throw AviaryError(.invalidState, message: "The run's network gateway is not running.")
    }

    /// Gives the VM's av-injector a password fake of the agent browser and its real value.
    public var setBrowserSecret:
        @Sendable (VMID, GatewayBrowserSecret) throws(AviaryError) -> Void =
            { _, _ throws(AviaryError) in
                throw AviaryError(
                    .invalidState, message: "The run's network gateway is not running.")
            }

    /// Gives the VM's av-injector cookies of a browser data scope.
    public var setBrowserCookies:
        @Sendable (VMID, [GatewayBrowserCookies]) throws(AviaryError) -> Void = {
            _, _ throws(AviaryError) in
            throw AviaryError(.invalidState, message: "The run's network gateway is not running.")
        }
    /// Drops a scope's sign-ins from the VM's av-injector.
    public var clearBrowserScope:
        @Sendable (VMID, GatewayBrowserClear) throws(AviaryError) -> Void = {
            _, _ throws(AviaryError) in
            throw AviaryError(.invalidState, message: "The run's network gateway is not running.")
        }
    /// Sets where the VM's gateway sends the cookies sites set.
    public var setCookieSink:
        @Sendable (VMID, (@Sendable (GatewayBrowserCookieSeen) -> Void)?) -> Void = { _, _ in }

    public init(
        certificate: @escaping @Sendable (VMID) -> String?,
        push: @escaping @Sendable (VMID, GatewayRule) throws(AviaryError) -> Void,
        stop: @escaping @Sendable (VMID) async -> Void,
        remove: @escaping @Sendable (VMID, String) throws(AviaryError) -> Void = {
            _, _ throws(AviaryError) in
            throw AviaryError(.invalidState, message: "The run's network gateway is not running.")
        },
        policy: @escaping @Sendable (VMID) -> RunGateway.LivePolicy? = { _ in nil },
        setMode: @escaping @Sendable (VMID, GatewayMode) throws(AviaryError) -> GatewayMode = {
            _, _ throws(AviaryError) in
            throw AviaryError(.invalidState, message: "The run's network gateway is not running.")
        }
    ) {
        self.setMode = setMode
        self.certificate = certificate
        self.push = push
        self.stop = stop
        self.remove = remove
        self.policy = policy
    }

    /// The gateways of `network`.
    public static func network(_ network: BuildNetwork) -> RunGatewayAccess {
        var access = RunGatewayAccess(
            certificate: { network.gateway(for: $0)?.caCertificatePEM },
            push: { vm, rule throws(AviaryError) in
                guard let gateway = network.gateway(for: vm) else {
                    throw AviaryError(
                        .invalidState, message: "The run's network gateway is not running.")
                }
                try gateway.push(allowRule: rule)
            },
            stop: { await network.gateway(for: $0)?.stop() },
            remove: { vm, id throws(AviaryError) in
                guard let gateway = network.gateway(for: vm) else {
                    throw AviaryError(
                        .invalidState, message: "The run's network gateway is not running.")
                }
                try gateway.push(removeRule: id)
            },
            policy: { network.gateway(for: $0)?.livePolicy() },
            setMode: { vm, mode throws(AviaryError) in
                guard let gateway = network.gateway(for: vm) else {
                    throw AviaryError(
                        .invalidState, message: "The run's network gateway is not running.")
                }
                return try gateway.push(setMode: mode)
            })
        access.answerKey = { vm, id, answer throws(AviaryError) in
            guard let gateway = network.gateway(for: vm) else {
                throw AviaryError(
                    .invalidState, message: "The run's network gateway is not running.")
            }
            try gateway.push(keyAnswer: answer, id: id)
        }
        access.setCredential = { vm, slot, secret throws(AviaryError) in
            guard let gateway = network.gateway(for: vm) else {
                throw AviaryError(
                    .invalidState, message: "The run's network gateway is not running.")
            }
            try gateway.push(setCredential: slot, secret: secret)
        }
        access.setBrowserSecret = { vm, item throws(AviaryError) in
            guard let gateway = network.gateway(for: vm) else {
                throw AviaryError(
                    .invalidState, message: "The run's network gateway is not running.")
            }
            try gateway.push(browserSecret: item)
        }
        access.setBrowserCookies = { vm, frames throws(AviaryError) in
            guard let gateway = network.gateway(for: vm) else {
                throw AviaryError(
                    .invalidState, message: "The run's network gateway is not running.")
            }
            try gateway.push(browserCookies: frames)
        }
        access.clearBrowserScope = { vm, clear throws(AviaryError) in
            guard let gateway = network.gateway(for: vm) else {
                throw AviaryError(
                    .invalidState, message: "The run's network gateway is not running.")
            }
            try gateway.push(clearBrowserScope: clear)
        }
        access.setCookieSink = { vm, sink in network.gateway(for: vm)?.setBrowserCookieSink(sink) }
        return access
    }
}

/// Takes the alerts of the record sink, which is made before the gateways, to the gateways.
public final class RunAlertRelay: Sendable {
    private let target = Mutex<(@Sendable (RunID, GatewayAlert) -> Void)?>(nil)

    public init() {}

    public func set(_ handler: @escaping @Sendable (RunID, GatewayAlert) -> Void) {
        target.withLock { $0 = handler }
    }

    public func forward(_ run: RunID, _ alert: GatewayAlert) {
        target.withLock { $0 }?(run, alert)
    }
}

/// The network gateways of runs: the plan, the secrets, the placeholders,
/// the records and the end of each run's gateway.
public final class LiveRunGateways: RunGateways {
    private let plans: GatewayPlans
    private let access: RunGatewayAccess
    private let credentials: CredentialStore
    private let minter: PlaceholderMinter
    private let records: any RunRecordBinding
    private let alerts = Mutex<[RunID: @Sendable (String) -> Void]>([:])
    /// The refresher of each run with a slot read from a link.
    private let refreshers = Mutex<[RunID: LinkedCredentialRefresher]>([:])
    /// What each run's sign-in ways add to its start. No secret.
    private let starts = Mutex<[RunID: RunSignInStart]>([:])
    /// The slots of each run's agent with their hosts, for the rules added live. No secret.
    private let agentSlots = Mutex<[RunID: [RunAgentCredential]]>([:])
    /// The clock of the refreshers; tests replace it.
    let refreshClock = Mutex(LinkedCredentialRefresher.Clock.live)
    /// The country table `run.network.blockCountries` is read from.
    private let countryTable: URL
    /// The links: a link way's token is read here at the start.
    private let links: HostKeychainLinks
    /// The sign-in files: a file way's token is read here at the start.
    private let hostFiles: RunHostFile.Reader

    /// `countryTable` defaults to `geoip.bin` in the app's `Contents/Resources`, beside
    /// `Contents/MacOS/aviaryd`. `links` defaults to links that read nothing.
    public init(
        plans: GatewayPlans, access: RunGatewayAccess, credentials: CredentialStore,
        minter: PlaceholderMinter = PlaceholderMinter(), records: any RunRecordBinding,
        countryTable: URL = LiveRunGateways.bundledCountryTable,
        links: HostKeychainLinks = .refusing(), hostFiles: RunHostFile.Reader = .live
    ) {
        self.links = links
        self.hostFiles = hostFiles
        self.countryTable = countryTable
        self.plans = plans
        self.access = access
        self.credentials = credentials
        self.minter = minter
        self.records = records
    }

    /// `geoip.bin` in the `Resources` folder beside the folder of the running executable.
    public static var bundledCountryTable: URL {
        let executable =
            Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return executable.resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/geoip.bin")
    }

    public func prepare(
        _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
        signIn: String?, handlers: RunGatewayHandlers
    ) async throws(AviaryError) -> [String: String] {
        agentSlots.withLock { $0[run] = agentCredentials }
        let owner = GatewayOwner.run(run)
        guard !plans.contains(owner) else {
            throw AviaryError(.conflict, message: "The \(owner) has a network plan already.")
        }
        // The firewall first: a block that cannot be enforced fails the start before any secret
        // is read. The table is read only when a country is blocked.
        let table = countryTable
        let blockRanges = try FirewallRanges.resolve(
            addresses: plan.blockAddresses, countries: plan.blockCountries,
            table: { () throws(AviaryError) -> GeoTable in
                try FirewallRanges.table(at: table, countries: plan.blockCountries)
            })
        var plan = plan
        var made: [GatewayCredential] = []
        var linked: [LinkedCredentialRefresher.Slot] = []
        var environment: [String: String] = [:]
        var start = RunSignInStart()
        do throws(AviaryError) {
            // The records of the slots, without a secret, for the
            // slots the agent's definition names.
            let named = plan.slots.contains { name in agentCredentials.contains { $0.slot == name }
            }
            let held = named ? try await storedSlots() : [:]
            var keys: [RunKeys.Key] = []
            if let scope = plan.keyScope {
                let added = try RunKeys.add(
                    try await keySlots(), to: plan, scope: scope,
                    agentCredentials: agentCredentials)
                plan = added.plan
                keys = try await withGrants(added.keys, scope: scope)
                start.notes = added.notes
            }
            // The credentials of an agent are alternatives. The rules of the ones the run
            // does not sign in with leave the plan, so their hosts get no credential and no rule.
            plan = Self.dropUnchosen(
                plan,
                unchosen: Self.unchosenSlots(
                    agentCredentials: agentCredentials, signIn: signIn, held: held))
            for name in plan.slots {
                let way = try Self.way(
                    name, agentCredentials: agentCredentials, signIn: signIn, held: held)
                let slot = try SlotName.checked(way?.slot ?? name)
                let (stored, readSecret) = try await read(slot)
                if let way {
                    // The record read must still be the one the way was picked by.
                    guard Self.stored(stored) == held[way.slot] else {
                        throw AviaryError(
                            .configInvalid,
                            message: "The credential slot \(way.slot) changed during the start. "
                                + "Start the run again.")
                    }
                }
                // A link or command way's token goes only to its own hosts, whatever
                // the slot's record says. Checked before the token is read.
                if let way, let destination = AgentDefinition.destination(of: way.choice.setup) {
                    guard !stored.hosts.isEmpty,
                        stored.hosts.allSatisfy(destination.hosts.contains)
                    else {
                        throw AviaryError(
                            .configInvalid,
                            message: "The credential slot \(way.slot) lists a host this sign-in "
                                + "may not go to. It may go only to "
                                + "\(destination.hosts.sorted().joined(separator: ", ")). Sign in "
                                + "again.")
                    }
                }
                // A link way's slot holds only the marker; the token is read from
                // the item now, without a prompt, and lives only in this run's gateway plan,
                // so it is wiped when the plan goes at the run's end. The VM still gets only
                // the placeholder below. Any other slot that holds the marker is refused.
                let resolved = try RunHostKeychain.resolve(
                    way?.choice, slot: slot.rawValue, stored: readSecret, links: links,
                    files: hostFiles)
                let secret = resolved.secret
                // The token of a link lives a few hours: the refresher reads it again before
                // it ends. The gateway's slot is the rule's credential name.
                if let expiresAt = resolved.expiresAt,
                    let reread = RunHostKeychain.reader(
                        way?.choice, slot: slot.rawValue, links: links, files: hostFiles)
                {
                    linked.append(
                        LinkedCredentialRefresher.Slot(
                            name: name, expiresAt: expiresAt, read: reread))
                }
                // A rule may send a slot's secret only to the hosts the slot names. Otherwise
                // a project file could send the secret to any host.
                for rule in plan.rules where rule.credential == name {
                    guard stored.hosts.contains(rule.host) else {
                        throw AviaryError(
                            .configInvalid,
                            message: "The rule \(rule.id) sends credential slot \(name) to a host "
                                + "the slot does not list. Add the host with `aviary credential "
                                + "set \(name)`, or change the rule.")
                    }
                }
                var placeholder: String
                do {
                    placeholder = try minter.mint(
                        run: run.rawValue, slot: slot, prefix: stored.placeholderPrefix)
                } catch {
                    throw (error as? AviaryError)
                        ?? AviaryError(.internal, message: "No placeholder could be made.")
                }
                if let way { start.launchArgs += way.choice.launchArgs }
                // The sign-in file of the way in the VM. Its access token is the placeholder
                // in the form of a JWT, and the gateway is given that whole text as the
                // placeholder.
                let signInFile = way?.choice.signInFile
                if let signInFile {
                    placeholder = RunSignInFile.accessPlaceholder(minted: placeholder)
                    start.homeFiles.append(
                        RunSignInFile.homeFile(
                            path: signInFile.path, accessToken: placeholder,
                            account: resolved.account, now: Date()))
                }
                switch stored.kind {
                case .header(let header, let format):
                    // The gateway's slot stays the rule's credential name.
                    made.append(
                        GatewayCredential(
                            slot: name, kind: .header, header: header.lowercased(),
                            prefix: stored.kind.formatPrefix, placeholder: placeholder,
                            secret: secret))
                    if let way {
                        // Only the chosen way's variable carries the placeholder. A sign-in file
                        // way gives it in the file only.
                        if signInFile == nil { environment[way.choice.environment] = placeholder }
                    } else if let variable = agentCredentials.first(where: { $0.slot == name })?
                        .environment(header: header, format: format)
                    {
                        // A slot the agent definition does not name: no
                        // variable carries its placeholder.
                        environment[variable] = placeholder
                    }
                case .basicAuth:
                    made.append(
                        GatewayCredential(
                            slot: name, kind: .basic, placeholder: placeholder, secret: secret))
                }
            }
            var given: [(key: RunKeys.Key, placeholder: String)] = []
            for key in keys {
                let (stored, secret) = try await read(key.slot.name)
                guard stored.hosts == key.slot.hosts, stored.use == key.slot.use,
                    stored.kind == key.slot.kind
                else {
                    throw AviaryError(
                        .configInvalid,
                        message: "The key \(key.slot.name) changed during the start. Start the run "
                            + "again.")
                }
                let placeholder: String
                do {
                    placeholder = try minter.mint(
                        run: run.rawValue, slot: key.slot.name, prefix: stored.placeholderPrefix)
                } catch {
                    throw (error as? AviaryError)
                        ?? AviaryError(.internal, message: "No placeholder could be made.")
                }
                made.append(RunKeys.credential(key, placeholder: placeholder, secret: secret))
                given.append((key, placeholder))
            }
            // The agent's own variables win: a key never takes the place of its sign-in.
            environment = RunKeys.environment(given).merging(environment) { _, own in own }
            // The headers of the copied MCP servers, read from the Mac's files
            // at the start. Each goes only to its own rule's host.
            for credential in plan.mcpCredentials.list {
                guard !made.contains(where: { $0.slot == credential.slot }),
                    plan.rules.contains(where: { $0.credential == credential.slot })
                else {
                    throw AviaryError(
                        .configInvalid,
                        message: "The MCP server credential \(credential.slot) has the slot of "
                            + "another credential, or no rule of its own.")
                }
                made.append(credential)
            }
            var entry = GatewayPlanEntry(
                mode: plan.mode, rules: plan.rules, deny: plan.deny,
                allowPrivate: plan.allowPrivate, credentials: made, caName: run.rawValue,
                onAttached: { [records, recordBodies = plan.recordBodies] vm in
                    records.bind(vm: vm, run: run, recordBodies: recordBodies)
                },
                onStopped: handlers.stopped)
            entry.modeRules = plan.modeRules
            entry.blockRanges = blockRanges
            entry.bypass = plan.bypass
            entry.fold = plan.fold
            entry.maxModelCalls = plan.maxModelCalls
            entry.onModelCallLimit = handlers.modelCallLimit
            entry.onModelGatewayCeiling = handlers.modelGatewayCeiling
            try plans.register(entry, for: owner)
            starts.withLock { $0[run] = start }
        } catch {
            minter.release(run: run.rawValue)
            throw error
        }
        alerts.withLock { $0[run] = handlers.alert }
        // Only a run with a slot read from a link gets a refresher; `release` cancels it. The
        // plan entry's start token is never sent again, so a push need not update it: the
        // entry is claimed once and its credentials are emptied then (`GatewayPlans.claim`), so the gateway cannot start a second time in one run.
        // The refresher starts before the gateway runs; a push refused meanwhile is retried.
        let notice = handlers.notice
        let refresher = LinkedCredentialRefresher.start(
            slots: linked, clock: refreshClock.withLock { $0 },
            push: { [plans, access] name, secret throws(AviaryError) in
                guard let vm = plans.vm(of: owner) else {
                    throw AviaryError(
                        .invalidState, message: "The run's network gateway is not running.")
                }
                try access.setCredential(vm, name, secret)
            },
            notice: { notice(.signInEndsSoon) })
        if let refresher { refreshers.withLock { $0[run] = refresher } }
        return environment
    }

    /// Whether the run has a refresher of linked tokens, for tests.
    func hasRefresher(run: RunID) -> Bool {
        refreshers.withLock { $0[run] != nil }
    }

    /// The way whose slot is read for the rule's credential `name`, or nil for a name the
    /// agent's definition does not name (today's path).
    static func way(
        _ name: String, agentCredentials: [RunAgentCredential], signIn: String?,
        held: [String: RunSignIn.Stored]
    ) throws(AviaryError) -> RunSignIn.Pick? {
        guard let credential = agentCredentials.first(where: { $0.slot == name }) else {
            return nil
        }
        // With several credentials, a way id of another of the
        // agent's credentials leaves this one to the agent; an id no credential names is
        // refused by `pick`.
        var wanted = signIn
        if let signIn, !credential.choices.contains(where: { $0.id == signIn }),
            RunSignIn.wayIds(agentCredentials).contains(signIn)
        {
            wanted = nil
        }
        return try RunSignIn.pick(credential, wanted: wanted, stored: { held[$0] })
    }

    public func signInStart(run: RunID) -> RunSignInStart {
        starts.withLock { $0[run] } ?? .none
    }

    /// The agent's credential slots the run does not sign in with. An
    /// agent with one credential has none. With several, the run's way is `signIn` when it
    /// names a way of one of them, else the first credential (definition order) that has a
    /// stored credential for one of its ways; every other credential is not chosen. Empty when
    /// none is chosen, so the start fails as before with `credentialMissing`.
    static func unchosenSlots(
        agentCredentials: [RunAgentCredential], signIn: String?,
        held: [String: RunSignIn.Stored]
    ) -> Set<String> {
        guard agentCredentials.count > 1 else { return [] }
        let chosen: RunAgentCredential?
        if let signIn {
            chosen = agentCredentials.first { $0.choices.contains { $0.id == signIn } }
        } else {
            chosen = agentCredentials.first { credential in
                (try? RunSignIn.pick(credential, wanted: nil, stored: { held[$0] })) != nil
            }
        }
        guard let chosen else { return [] }
        return Set(agentCredentials.map(\.slot).filter { $0 != chosen.slot })
    }

    /// The plan without the rules that name an unchosen slot, in every mode's set.
    static func dropUnchosen(_ plan: RunNetworkPlan, unchosen: Set<String>) -> RunNetworkPlan {
        guard !unchosen.isEmpty else { return plan }
        func kept(_ rule: GatewayRule) -> Bool { !unchosen.contains(rule.credential ?? "") }
        var plan = plan
        plan.rules = plan.rules.filter(kept)
        plan.modeRules.allowlist = plan.modeRules.allowlist.filter(kept)
        plan.modeRules.open = plan.modeRules.open.filter(kept)
        plan.slots = plan.slots.filter { !unchosen.contains($0) }
        return plan
    }

    /// What a slot's record holds for `RunSignIn`, without its secret.
    static func stored(_ slot: CredentialSlot) -> RunSignIn.Stored {
        switch slot.kind {
        case .header(let header, let format):
            return RunSignIn.Stored(header: header, format: format, hosts: slot.hosts)
        case .basicAuth:
            return RunSignIn.Stored(header: nil, format: nil, hosts: slot.hosts)
        }
    }

    /// The records that have a secret, by slot name. A record without its
    /// secret is not a credential, so it counts as empty.
    private func storedSlots() async throws(AviaryError) -> [String: RunSignIn.Stored] {
        do {
            var held: [String: RunSignIn.Stored] = [:]
            for listing in try await credentials.listWithSecretState() where listing.hasSecret {
                held[listing.slot.name.rawValue] = Self.stored(listing.slot)
            }
            return held
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The credential slots could not be listed.")
        }
    }

    /// `keys` with the hosts for which the person said "always" in this project. A policy that
    /// does not allow the kind or that answer leaves every host with a question.
    private func withGrants(
        _ keys: [RunKeys.Key], scope: RunKeyScope
    ) async throws(AviaryError) -> [RunKeys.Key] {
        guard !keys.isEmpty, scope.keepsKeyAnswers else { return keys }
        do {
            let allowed = try await credentials.allowedHosts(project: scope.project)
            return keys.map { key in
                var key = key
                key.allowedHosts = allowed[key.slot.name.rawValue] ?? []
                return key
            }
        } catch {
            throw AviaryError(.internal, message: "The answers about keys could not be read.")
        }
    }

    /// The keys of the person that have a secret, by name.
    private func keySlots() async throws(AviaryError) -> [CredentialSlot] {
        do {
            return try await credentials.listWithSecretState()
                .filter { $0.hasSecret && $0.slot.use != nil }.map(\.slot)
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.internal, message: "The keys could not be listed.")
        }
    }

    private func read(_ slot: SlotName) async throws(AviaryError) -> (CredentialSlot, Secret) {
        do {
            let found = try await credentials.readForRun(slot: slot)
            return (found.slot, found.secret)
        } catch let error as AviaryError where error.code == .credentialMissing {
            throw AviaryError(
                .credentialMissing,
                message: "The credential slot \(slot) holds no credential, and the run's rules "
                    + "need it. Set it with `aviary credential set \(slot)`.")
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(
                .internal, message: "The credential slot \(slot) could not be read.")
        }
    }

    public func caCertificate(run: RunID) throws(AviaryError) -> String? {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(
                .internal, message: "The run's VM did not get its network gateway.")
        }
        return access.certificate(vm) ?? ""
    }

    public func stoppedMessage(run: RunID) -> String? {
        plans.stoppedMessage(of: .run(run))
    }

    public func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.rawValue) has no running network gateway, so the rule "
                    + "cannot be added to it.")
        }
        // A rule added live (an access answer) is held to the same credential limits
        // as the rules of the start.
        // Without the run's slots the floor of a credential cannot be known.
        let slots = agentSlots.withLock { $0[run] }
        guard allowRule.credential == nil || slots != nil else {
            throw AviaryError(
                .invalidState,
                message: "The slots of the run \(run.rawValue) are not known, so the rule "
                    + "\(allowRule.id) with a credential cannot be added to it.")
        }
        try AgentRules.checkCredentialSchema(
            allowRule, agentCredentials: slots ?? [],
            where: "The rule \(allowRule.id)")
        try access.push(vm, allowRule)
    }

    public func push(browserSecret item: GatewayBrowserSecret, run: RunID) async throws(AviaryError)
    {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.rawValue) has no running network gateway, so the typed "
                    + "password cannot be used.")
        }
        try access.setBrowserSecret(vm, item)
    }

    public func push(browserCookies: [GatewayBrowserCookies], run: RunID) async throws(AviaryError)
    {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.rawValue) has no running network gateway, so no sign-in "
                    + "can be used.")
        }
        try access.setBrowserCookies(vm, browserCookies)
    }

    public func push(clearBrowserScope: GatewayBrowserClear, run: RunID) async throws(AviaryError) {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.rawValue) has no running network gateway.")
        }
        try access.clearBrowserScope(vm, clearBrowserScope)
    }

    public func setBrowserCookieSink(
        run: RunID, _ sink: (@Sendable (GatewayBrowserCookieSeen) -> Void)?
    ) {
        guard let vm = plans.vm(of: .run(run)) else { return }
        access.setCookieSink(vm, sink)
    }

    /// Answers a key question of the gateway of `run`.
    public func push(
        keyAnswer answer: GatewayKeyAnswer, id: UInt64, run: RunID
    ) async throws(AviaryError) {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(.invalidState, message: "The run has no network gateway.")
        }
        try access.answerKey(vm, id, answer)
    }

    public func push(removeRule id: String, run: RunID) async throws(AviaryError) {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.rawValue) has no running network gateway, so no rule "
                    + "can be removed.")
        }
        try access.remove(vm, id)
    }

    public func push(setMode mode: GatewayMode, run: RunID) async throws(AviaryError)
        -> GatewayMode
    {
        guard let vm = plans.vm(of: .run(run)) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.rawValue) has no running network gateway, so its mode "
                    + "cannot change.")
        }
        return try access.setMode(vm, mode)
    }

    public func livePolicy(run: RunID) -> RunGateway.LivePolicy? {
        plans.vm(of: .run(run)).flatMap { access.policy($0) }
    }

    public func release(run: RunID) async {
        // The refresher ends with the run, before its gateway goes.
        refreshers.withLock { $0.removeValue(forKey: run) }?.cancel()
        alerts.withLock { _ = $0.removeValue(forKey: run) }
        starts.withLock { _ = $0.removeValue(forKey: run) }
        agentSlots.withLock { _ = $0.removeValue(forKey: run) }
        let vm = plans.remove(.run(run))
        minter.release(run: run.rawValue)
        if let vm {
            await records.unbind(vm: vm)
            await access.stop(vm)
        }
    }

    /// An alert blocked a request; the run gets a note and goes on. The note
    /// names the kind, the host and the slot. The helper's own text is not used, and a host
    /// that holds one of the run's placeholders is not shown.
    public func alert(run: RunID, _ alert: GatewayAlert) {
        self.alert(run: run, kind: alert.kind, host: alert.host, slot: alert.slot)
    }

    /// The note of an alert from its kind, host and slot. A field that holds one of the run's
    /// placeholders is shown as `(hidden)`.
    public func alert(run: RunID, kind: String, host: String, slot: String) {
        guard let handler = alerts.withLock({ $0[run] }) else { return }
        let shown = { (field: String) -> String in
            self.minter.holdsPlaceholder(of: run.rawValue, in: field)
                ? "(hidden)" : Self.printable(field)
        }
        var text = "The network gateway blocked a request (\(shown(kind)))"
        if !host.isEmpty { text += " to \(shown(host))" }
        if !slot.isEmpty { text += " for credential slot \(shown(slot))" }
        handler(text + ". The run goes on.")
    }

    /// Printable ASCII only, at most 64 characters.
    private static func printable(_ text: String) -> String {
        let kept = text.unicodeScalars.prefix(64).filter { $0.value >= 0x20 && $0.value < 0x7F }
        return String(String.UnicodeScalarView(kept))
    }
}

extension SlotName {
    /// The slot name, or `configInvalid` without the rejected text.
    static func checked(_ name: String) throws(AviaryError) -> SlotName {
        guard SlotName.isValid(name), let slot = try? SlotName(name) else {
            throw AviaryError(
                .configInvalid, message: "A rule names a credential slot that is not valid.")
        }
        return slot
    }
}

// MARK: Heartbeats

extension RunState {
    /// A state a run never leaves.
    fileprivate var isEnd: Bool {
        self == .completed || self == .failed || self == .interrupted
    }
}

/// The daemon's heartbeat timers: one task per running run, writing a `lifecycle` event with
/// `marker` = `heartbeat` each interval. The timer is the daemon's own; the guest has no part
/// in it. A beat is written only while the run's row says `running` or `paused` and no end
/// marker exists,
/// so a late beat never follows the end marker.
final class RunHeartbeats: Sendable {
    private let database: AviaryDatabase
    private let interval: Duration
    private let now: @Sendable () -> EpochMicroseconds
    private let tasks = Mutex<[String: Task<Void, Never>]>([:])

    private let seals: SealKeyHolder
    private let eventLoss: EventLossReporter?

    init(
        database: AviaryDatabase, interval: Duration,
        now: @escaping @Sendable () -> EpochMicroseconds, seals: SealKeyHolder = SealKeyHolder(),
        eventLoss: EventLossReporter? = nil
    ) {
        self.eventLoss = eventLoss
        self.database = database
        self.interval = interval
        self.now = now
        self.seals = seals
    }

    func start(_ id: RunID) {
        let database = database
        let interval = interval
        let now = now
        let seals = seals
        let eventLoss = eventLoss
        let task = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                let time = now()
                do {
                    try await database.write { db in
                        let state = try db.run(id: id)?.state
                        guard state == .running || state == .paused else { return }
                        let ended =
                            try Int.fetchOne(
                                db,
                                sql: """
                                    SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'lifecycle'
                                    AND json_extract(attrs, '$.marker') = 'end'
                                    """, arguments: [id.rawValue]) ?? 0
                        guard ended == 0 else { return }
                        try db.appendEvent(
                            Event(
                                runId: id, id: 0, ts: time, kind: .lifecycle, source: .hostVM,
                                trust: .host, summary: "Run heartbeat", status: .ok,
                                attrs: .object(["marker": .string("heartbeat")])))
                        // With each heartbeat, a seal over the run head and the install head.
                        try db.sealHeads(id, keys: seals.current, ts: time, atEnd: false)
                    }
                } catch {
                    Self.beatFailed(error, run: id, eventLoss: eventLoss)
                }
            }
        }
        let old = tasks.withLock { $0.updateValue(task, forKey: id.rawValue) }
        old?.cancel()
    }

    /// A beat that failed. A beat cancelled by the run's end is no loss; any
    /// other failure is reported, also one that comes while the run ends.
    static func beatFailed(_ error: any Error, run: RunID, eventLoss: EventLossReporter?) {
        if error is CancellationError { return }
        eventLoss?.eventNotWritten(run: run, kind: "lifecycle", error: error)
    }

    func stop(_ id: RunID) {
        tasks.withLock { $0.removeValue(forKey: id.rawValue) }?.cancel()
    }
}

/// The `sleep` and `wake` markers.
public enum SleepMarkers {
    /// Writes a `lifecycle` marker `sleep` or `wake` at `ts` in every live run (running or
    /// paused, with no end marker). The verifier accepts a gap between heartbeats that a
    /// `sleep` marker begins. A failed write is not silent: each run it covered is
    /// reported to `eventLoss`.
    public static func write(
        _ marker: String, ts: EpochMicroseconds, database: AviaryDatabase,
        eventLoss: EventLossReporter? = nil
    ) async {
        let attempted = Mutex<[RunID]>([])
        do {
            try await database.write { db in
                // Every live id is known before the first append.
                let live = try db.activeRuns().filter {
                    $0.state == .running || $0.state == .paused
                }
                attempted.withLock { $0 = live.map(\.id) }
                for run in live {
                    let ended =
                        try Int.fetchOne(
                            db,
                            sql: """
                                SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'lifecycle'
                                AND json_extract(attrs, '$.marker') = 'end'
                                """, arguments: [run.id.rawValue]) ?? 0
                    guard ended == 0 else { continue }
                    try db.appendEvent(
                        Event(
                            runId: run.id, id: 0, ts: ts, kind: .lifecycle, source: .hostVM,
                            trust: .host, summary: "Mac \(marker)", status: .ok,
                            attrs: .object(["marker": .string(marker)])))
                }
            }
        } catch {
            let ids = attempted.withLock { $0 }
            if ids.isEmpty {
                // The list of live runs could not be read: no run to name, but a storage fault
                // still reaches the log health.
                eventLoss?.writeFault(what: "sleep marker", error: error)
            }
            for id in ids {
                eventLoss?.eventNotWritten(run: id, kind: "lifecycle", error: error)
            }
        }
    }
}

// MARK: Seals

extension GRDB.Database {
    /// Writes a seal over the head of run `id` and one over the installation log, inside the
    /// caller's transaction. Each seal skips a head its newest seal already covers, so an idle run and N runs over one install head write nothing new. A seal
    /// that cannot be made never fails the run's move or heartbeat. It is logged and noted by
    /// `Seals.noteUnavailable`: a `system` event in the run (not at its end, so nothing follows
    /// the end marker) and one install-log entry. A chain that no longer checks is such
    /// a fault. `pending` keys write nothing during the run; at its end they write the note in
    /// the install log only, since no later heartbeat reaches an
    /// ended run. Each write runs in its own savepoint, and a storage fault
    /// (disk full, I/O) is thrown, never swallowed.
    ///
    /// False when the seals have to wait: for the keys, or for the person who confirms an older
    /// log (`SealWriteError.markRefused`).
    @discardableResult
    func sealHeads(_ id: RunID, keys state: SealKeyState, ts: EpochMicroseconds, atEnd: Bool)
        throws -> Bool
    {
        // The end is dealt with here, so the late step at the end of the transaction passes it by.
        if atEnd { noteSealed(id) }
        let keys: SealKeys
        switch state {
        case .pending:
            guard atEnd else { return false }
            let reason = "the seal keys were still loading when run \(id.rawValue) ended"
            try noteSealUnavailable(runId: id.rawValue, event: false, reason: reason, ts: ts)
            return false
        case .unavailable(let reason):
            try noteSealUnavailable(runId: id.rawValue, event: !atEnd, reason: reason, ts: ts)
            return false
        case .ready(let ready): keys = ready
        }
        let run = Result {
            try savepoint { try Seals.sealRun(id.rawValue, keys: keys, ts: ts, in: self) }
        }
        let install = Result {
            try savepoint { try Seals.sealInstall(keys: keys, ts: ts, in: self) }
        }
        var done = true
        for case .failure(let error) in [run.map { _ in () }, install.map { _ in () }] {
            if (error as? SealWriteError)?.isMarkRefusal == true { done = false }
            if Seals.isStorageFault(error) { throw error }
            let reason = String(describing: error)
            AviaryLog.logger("runs").error(
                "run \(id.rawValue, privacy: .public) seal not written: \(reason, privacy: .public)"
            )
            try noteSealUnavailable(runId: id.rawValue, event: !atEnd, reason: reason, ts: ts)
        }
        return done
    }

    /// `Seals.noteUnavailable` in a savepoint: a storage fault is thrown, any other fault is
    /// logged and dropped.
    func noteSealUnavailable(
        runId: String?, event: Bool = true, reason: String, ts: EpochMicroseconds
    ) throws {
        do {
            try savepoint {
                try Seals.noteUnavailable(
                    runId: runId, event: event, reason: reason, ts: ts, in: self)
            }
        } catch {
            if Seals.isStorageFault(error) { throw error }
            AviaryLog.logger("runs").error(
                "seal unavailable not noted: \(String(describing: error), privacy: .public)")
        }
    }

    /// Runs `body` in a savepoint and returns its value; a throw rolls back only the savepoint.
    private func savepoint<T>(_ body: () throws -> T) throws -> T {
        var value: T?
        try inSavepoint {
            value = try body()
            return .commit
        }
        guard let value else { throw AviaryError(.internal, message: "savepoint gave no value") }
        return value
    }
}

// MARK: Lifecycle events

extension GRDB.Database {
    /// The result goes into `runs.stats`, and the row is a `system` event.
    /// The text is the program's, so its source is `guest.terminal` and its trust `agent`.
    fileprivate func setTaskEnd(
        _ id: RunID, _ task: RunTaskEnd, at time: EpochMicroseconds
    ) throws {
        let result = task.result
        try setRunStat(id: id, HeadlessResult.member, try HeadlessResult.record(result))
        guard task.inTimeline else { return }
        var attrs: [String: RecordJSON] = [
            "note": .string("task-result"), "reason": .string(result.endReason.rawValue),
            "error": .bool(result.isError),
        ]
        if let refused = result.refusedToolCalls { attrs["refused"] = .int(Int64(refused)) }
        try appendEvent(
            Event(
                runId: id, id: 0, ts: time, kind: .system, source: .guestTerminal, trust: .agent,
                summary: Event.truncatedSummary(HeadlessResult.summary(result)),
                status: result.isError ? .error : .ok, attrs: .object(attrs)))
    }

    /// The limit that ended the run, in words and for the record of its end.
    private static func limitReached(_ run: Run) -> (why: String, attrs: [String: RecordJSON])? {
        if let minutes = RunTimeLimit.reached(run) {
            return (
                RunTimeLimit.reason(minutes),
                ["reason": .string(RunEndReason.timeLimit.rawValue)]
            )
        }
        if let of = RunModelGateway.reached(run) {
            return (
                RunModelGateway.reason(of),
                ["reason": .string(RunEndReason.modelGatewayCeiling.rawValue)]
            )
        }
        return RunModelCalls.reached(run).map { calls in
            (
                RunModelCalls.reason(calls),
                [
                    "reason": .string(RunEndReason.modelCallLimit.rawValue),
                    RunModelCalls.member: .int(Int64(calls)),
                ]
            )
        }
    }

    /// The lifecycle event of a move of run `id`, or nil for a state that has none (Queued and
    /// Starting). Source `host.vm`, trust `host`. The exit code and the failure reason are read
    /// from the row, which the coordinator fills before the move.
    ///
    /// The event of a move to Failed carries the reason, and the event of a move
    /// to Completed carries the exit code, when the row has them.
    fileprivate func lifecycleEvent(
        _ id: RunID, from: RunState?, to state: RunState, at time: EpochMicroseconds,
        marker: Bool = true, heartbeatSeconds: Int64? = nil
    ) throws -> Event? {
        var status = EventStatus.ok
        let summary: String
        var limit: (why: String, attrs: [String: RecordJSON])?
        switch state {
        case .queued, .starting:
            return nil
        case .running:
            summary = from == .paused ? "Run resumed" : "Run started"
        case .paused:
            summary = "Run paused"
        case .completed:
            let code = try run(id: id)?.exitCode
            summary = code.map { "Run completed (exit \($0))" } ?? "Run completed"
        case .failed:
            status = .error
            var reason: String?
            if case .object(let members)? = try run(id: id)?.stats,
                case .string(let text)? = members["failureReason"]
            {
                reason = text
            }
            summary = reason.map { "Run failed: \($0)" } ?? "Run failed"
            // A step after the limit failed; the reason of the end is still the limit.
            limit = try run(id: id).flatMap(Self.limitReached)
        case .interrupted:
            // The row says that the run reached a limit.
            limit = try run(id: id).flatMap(Self.limitReached)
            summary = limit.map { "Run interrupted: " + $0.why } ?? "Run interrupted"
        }
        var attrs: [String: RecordJSON] = ["state": .string(state.rawValue)]
        if let limit { attrs.merge(limit.attrs) { _, new in new } }
        // The first move to Running is the start marker; a move to an end state is
        // the end marker. A resume after a pause is neither.
        // The recovery after a crash writes no marker.
        if !marker {
        } else if state == .running && from != .paused {
            attrs["marker"] = .string("start")
            // The clock source is recorded once per run, on the start marker.
            attrs["clock"] = .string("host-realtime")
            // How often a heartbeat comes, so a reader knows what a gap is in this run.
            if let heartbeatSeconds { attrs["heartbeatSeconds"] = .int(heartbeatSeconds) }
            // The policy the run started with, or `none`. A run whose policy
            // was never recorded (an older run) says nothing.
            if case .object(let members)? = try run(id: id)?.stats, let policy = members["policy"] {
                attrs["policy"] = policy
            }
        } else if state.isEnd {
            attrs["marker"] = .string("end")
        }
        // The first event of a run whose project fails open says so.
        // It goes on the run's first lifecycle event, whichever that is.
        if case .object(let members)? = try run(id: id)?.stats,
            members["failClosed"] == .bool(false),
            try Int.fetchOne(
                self, sql: "SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'lifecycle'",
                arguments: [id.rawValue]) == 0
        {
            attrs["failClosed"] = .bool(false)
        }
        return Event(
            runId: id, id: 0, ts: time, kind: .lifecycle, source: .hostVM, trust: .host,
            summary: Event.truncatedSummary(summary), status: status,
            attrs: .object(attrs))
    }
}

extension PolicyLogStamp {
    /// The installation log's facts of the stamp a run takes.
    public init(_ stamp: PolicyStamp) {
        self.init(
            id: stamp.id, version: stamp.version, source: stamp.source.rawValue,
            sha384: stamp.sha384, fetchedAt: stamp.fetchedAt,
            layers: (stamp.layers ?? []).map {
                PolicyLogStamp(
                    id: $0.id, version: $0.version, source: $0.source.rawValue, sha384: $0.sha384,
                    fetchedAt: $0.fetchedAt)
            })
    }
}
