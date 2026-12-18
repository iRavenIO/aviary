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
// asks for the real home folder or the real data folder; the daemon passes them in (task 14).

// MARK: Records

/// The `runs` table behind `RunRecords`.
public struct StoredRunRecords: RunRecords {
    private let database: AviaryDatabase
    private let now: @Sendable () -> EpochMicroseconds

    /// `now` stamps the lifecycle event of a move that has no time of its own (pause, resume).
    public init(
        database: AviaryDatabase,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds }
    ) {
        self.database = database
        self.now = now
    }

    public func insert(_ run: Run) async throws(AviaryError) {
        try await write { try $0.insertRun(run) }
    }

    public func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?
    ) async throws(AviaryError) {
        // The lifecycle event (ruling E5) is written in the same transaction as the move, so a
        // move that fails leaves no event and an event never exists without its move.
        let fallback = now()
        let before: RunState?
        do throws(AviaryError) {
            before = try await write { db in
                let before = try db.run(id: id)?.state
                try db.updateRunState(id: id, to: state, startedAt: startedAt, endedAt: endedAt)
                if let event = try db.lifecycleEvent(
                    id, from: before, to: state, at: endedAt ?? startedAt ?? fallback)
                {
                    try db.appendEvent(event)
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
    }

    private static let log = AviaryLog.logger("runs")

    public func setVM(_ id: RunID, vm: VMID) async throws(AviaryError) {
        try await write { try $0.setRunVM(id: id, vmId: vm) }
    }

    /// E82: a `lifecycle` event of source `host.vm`, trust `host`, with the attribute `event`
    /// set to `standby` or `wake`, so the trace shows it with the other host events.
    public func recordHostEvent(_ id: RunID, _ event: RunHostEvent) async throws(AviaryError) {
        let time = now()
        try await write { db in
            try db.appendEvent(
                Event(
                    runId: id, id: 0, ts: time, kind: .lifecycle, source: .hostVM, trust: .host,
                    summary: Event.truncatedSummary(event.summary), status: event.status,
                    attrs: .object(["event": .string(event.name)])))
        }
    }

    /// Ruling L7: the notice is a `system` event of source `host.vm`, trust `host`. A notice that
    /// breaks a limit of `MacCopyChange` is refused, never cut.
    public func recordMacCopyChange(_ id: RunID, _ change: MacCopyChange) async throws(AviaryError)
    {
        guard change.runId == id.rawValue, let event = change.event(at: now()) else {
            throw change.violation
                ?? AviaryError(.invalidState, message: "The notice names another run.")
        }
        try await write { try $0.appendEvent(event) }
    }

    /// A daemon notice is a `system` event, like the notice of a changed Mac copy; `attrs.note`
    /// names it. Its source and trust are the notice's: `host.vm` and `host` for the daemon's
    /// own, `agent.hook` and `agent` for a mode the agent's hook reported.
    public func recordHostNotice(_ id: RunID, _ notice: RunHostNotice) async throws(AviaryError) {
        let time = now()
        try await write { db in
            try db.appendEvent(
                Event(
                    runId: id, id: 0, ts: time, kind: .system, source: notice.source,
                    trust: notice.trust,
                    summary: Event.truncatedSummary(notice.summary), status: .ok,
                    attrs: .object(["note": .string(notice.note)])))
        }
    }

    /// Ruling M1: a state of a forwarded port is a `system` event of the run. A state that
    /// breaks a limit of `PortForwardState` is refused, never cut.
    public func recordPortForwardState(_ id: RunID, _ state: PortForwardState)
        async throws(AviaryError)
    {
        guard state.runId == id.rawValue, let event = state.event(at: now()) else {
            throw state.violation
                ?? AviaryError(.invalidState, message: "The port state names another run.")
        }
        try await write { try $0.appendEvent(event) }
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

    /// Keeps the other members of `runs.stats`, such as the checkpoint's summary (M4 task 10).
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

    private func write<T: Sendable>(
        _ body: @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await database.write(body)
        } catch let error as AviaryError {
            throw error
        } catch {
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
/// The folders of a Direct mount run of several roots (desktop SSH plan, D5a), opened by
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

/// The workspace of a run, made by the task 9 engine on the real files.
public struct LiveRunWorkspaces: RunWorkspaces {
    private let data: DataFolder
    private let forbidden: ForbiddenFolders
    private let folderProbe: @Sendable (String) throws(AviaryError) -> Void
    /// The run records, read before a run folder is discarded (ruling E90). Nil: not read.
    private let database: AviaryDatabase?

    /// The saved agent state below the data folder (plan ruling T15).
    public var agentStates: AgentStateStore? { AgentStateStore(storageRoot: data.root.path) }

    /// - Parameters:
    ///   - folderProbe: the check that the daemon can read a project root (plan ruling T6).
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

    /// Plan ruling T6, amendment B9: the folder probe comes first, so a folder macOS or the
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

    /// Desktop SSH plan, D3c: the roots go through `DirectRoots.open` (D5a), so every root has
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
        return await Task.detached {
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
            try await Task.detached {
                let folder = try data.shareFolder(vm)
                let share = try ShareRoot.open(
                    path: folder.path, forbidden: forbidden, kind: .workspace)
                defer { share.close() }
                let builder = WorkspaceBuilder(
                    data: data, vmLocalNames: config.vmLocalNames, exclude: config.exclude)
                let outcome = try builder.build(project: root, share: share, run: run, vm: vm)
                // H36: the folder this run was made from, for the checks of apply and Undo.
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
            try await Task.detached {
                // H36: the source's changes were made against the folder it was started on. A
                // folder replaced since is refused, as apply refuses it; a source made before
                // H36 has no file and is checked against the project's record when opened.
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

    /// The folders the guest covers with empty VM-local folders (spec 9.4): each configured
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

    /// Ruling L5: the further folders are opened and checked, then closed again.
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

    /// Ruling L5: checks the further folders again and clones them into the share.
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
            try await Task.detached {
                let folder = try data.shareFolder(vm)
                // Review L3: the share holds the workspace that was just built from the scanned
                // project, so it is not scanned again; its identity checks still run.
                let share = try ShareRoot.open(
                    path: folder.path, forbidden: forbidden, kind: .workspace, scan: false)
                defer { share.close() }
                return try VolumeBuilder(
                    data: data, forbidden: forbidden, exclude: config.exclude,
                    minimumFreeBytes: FreeSpace.runMinimumBytes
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
            try await Task.detached {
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

    /// Ruling L7: the project's baseline is `runs/<run-id>/baseline`; a further folder's is its
    /// clone `vms/<vm-id>/share/volumes/<n>`, which the VM sees read-only. Empty when the share
    /// folder has no valid path. The project folder names its workspace, `share/workspace`,
    /// so the watcher can bring Mac changes in (next version plan, E4); the coordinator clears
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
        // Next version plan, E5: a further folder is read-only in the VM and is its own copy, so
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
        // E90: a cleaned run has no workspace; its checkpoint and its `cleanedAt` show its
        // folder still holds the run's work.
        let checkpoint = data.runFolder(run).appendingPathComponent("checkpoints/1")
        guard !Self.isRealFolder(checkpoint) else { return }
        if let database {
            let cleaned: Bool
            do {
                cleaned = try await database.read { try $0.run(id: run)?.cleanedAt != nil }
            } catch {
                // Spec is silent: a folder whose run can't be read is kept, not deleted.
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

/// The VM manager of task 6, for run VMs.
/// The watchers of the Mac's copy of the active runs (ruling L7), one per run.
public final class LiveMacCopyWatchers: RunMacCopyWatching, Sendable {
    private let watchers = Mutex<[RunID: MacCopyWatcher]>([:])
    private let timer: any MacCopyTimer
    private let watchFileSystem: Bool
    /// The change service's gate and forbidden folders, also for `takeMacVersion` (E6).
    public let gate: MacSyncGate?
    public let forbidden: [FolderIdentity]

    /// `watchFileSystem: false` is for tests that feed events by hand. `gate` is the change
    /// service's (stage E review, S1); `forbidden` its forbidden folders (N1).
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
        let started = try await manager.start(
            VMStartRequest(
                role: .run, imageId: request.image.id, sourceDisk: request.image.disk,
                cpuCount: request.cpus, memorySize: request.memoryBytes, keepVM: true,
                runId: request.runId, share: request.share, directRoot: request.directRoot,
                directRoots: request.directRoots),
            sinks: sinks)
        return RunVMHandle(id: started.id, channels: started.channels)
    }

    public func stop(_ id: VMID) async throws(AviaryError) -> VMStopReason {
        try await manager.stop(id)
    }

    public func waitUntilStopped(_ id: VMID) async {
        await manager.waitUntilStopped(id)
    }

    public func recoverAfterRestart() async throws(AviaryError) -> [VMID] {
        try await manager.recoverAfterRestart()
    }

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

/// The final checkpoint and its change set (M4 plan task 10b, rulings H3, H4).
extension FinalCheckpoints: RunCheckpointing {}

/// The clean-up and the measure at the end of a run (ruling E92).
extension ChangeService: RunCleaning {}
extension ChangeService: RunChangeCarrying {}

/// Makes the daemon's `FinalCheckpoints`, so the daemon target needs no AviaryChanges import.
public enum LiveRunCheckpoints {
    /// The live checkpoints: av-diff from `helpers` under `diff.sb` from `sandboxProfiles`
    /// (ruling H5), the VM paused for the reason `checkpoint` and stopped by `manager`, and the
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

/// Makes the fan-out of a run and attaches its first terminal (spec 14.3, plan ruling T3). With
/// `runFolder` set, the run's terminal is recorded in that folder (ruling T4).
/// A relay that records the run's terminal (ruling T4). Before the coordinator deletes a run
/// folder it waits here until the recorder has closed its file, so the recorder never creates
/// `terminal.cast` in a folder that is being deleted (review B, B-10).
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

    /// `recordingStopped` hears why a recording could not open or stopped, once per run (ruling
    /// T11); the daemon logs it.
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

    public init(
        load: @escaping @Sendable (String) throws(AviaryError) -> AgentDefinition,
        hookSet: (@Sendable (String, String) throws -> Data)? = nil
    ) {
        self.load = load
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
        // Amendment C59: a definition whose decoder does not match its schema rules is refused
        // here, at run start, before any VM work.
        try AgentRules.checkDecoder(definition)
        return RunAgentLaunch(
            displayName: definition.name, argv: definition.launchArgv,
            persist: definition.persist,
            credentials: RunAgentCredential.from(definition),
            rules: AgentRules.builtIn(definition.rules),
            skipPermissionsArgs: definition.launch?.skipPermissionsArgs ?? [],
            resumeArgs: definition.launch?.resumeArgs,
            continueArgs: definition.launch?.continueArgs,
            modelOptions: definition.modelOptions, context: definition.context,
            sessionLayout: Self.finderLayout(definition.launch?.sessionLayout ?? .claudeProjects),
            // Amendment C69: how the agent takes the task text.
            promptArgs: definition.launch?.promptArgs, guidePath: definition.guidePath)
    }

    /// The finder layout of a definition's `launch.sessionLayout` (amendment C59).
    static func finderLayout(
        _ layout: AgentDefinition.Launch.SessionLayout
    ) -> AgentSessionFinder.Layout {
        switch layout {
        case .claudeProjects: .claudeProjects
        case .codexRollouts: .codexRollouts
        }
    }
}

// MARK: Images

/// Review 1, M2: the automatic base builds that failed, kept in memory until the daemon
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

/// `ImageStore.bootChoice` behind `RunImageSource` (ruling R13).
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

    /// The base image part of a run start (ruling K2): what the daemon would build now, and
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
    ///   - customImages: the golden images a person prepared by hand (premium plan, phase E).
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

    /// The order of premium plan, phase E, 1.13: the run's golden image tag, the pin, the
    /// stored golden image choice, then the project image or the base (spec 8.6). A golden image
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
            // Review 1, L5: a project image that can boot does not need its base now.
            let plain = try await plainChoice(
                projectId: projectId, agentId: agentId, settings: values)
            if case .boot = plain { return Self.noted(plain, note) }
            return .wait(startBuild: true, reason: Self.buildingMissingBase)
        case .outOfDate:
            return .wait(startBuild: true, reason: Self.buildingOutOfDateBase)
        case .none:
            break
        }
        return Self.noted(
            try await plainChoice(projectId: projectId, agentId: agentId, settings: values), note)
    }

    /// The golden image of 1.13 steps 1 and 3, with the project's current canonical root for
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
    /// The tag passed the tag rule (1.6), so it holds no terminal control.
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
    // Spec is silent: `BuildTrigger` has no case for a run start. A missing base records
    // `base` (the base itself is what is needed); an out of date one records `guestUpdate`, the
    // usual cause, since its key covers the guest binary, the agent version and the definition.
    static func trigger(_ need: BaseNeed) -> BuildTrigger {
        need == .missing ? .base : .guestUpdate
    }

    /// The reasons a Queued run shows while its base builds.
    public static let buildingMissingBase = "building the base image, which is missing"
    public static let buildingOutOfDateBase = "building the base image, which is out of date"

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
        // Review 1, M2: an out of date base whose automatic build failed is used as it is.
        if need == .outOfDate, let expected, failedBases.contains(expected) { return .none }
        return need
    }

    /// The choice of spec 8.6 with the base as it is.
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

    /// Spec 8.8 step 1: the run's pin names one version of the project's image. It boots only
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
        guard let image = versions.first(where: { $0.version == version }),
            image.state == .ready, store.hasDisk(image),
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
            // Review 1, M2: an out of date base is not built again for the same expectation
            // until the daemon restarts or a person asks. A missing base may be tried again.
            if need == .outOfDate, let expected = base.expectation(agentId, definition) {
                failedBases.record(expected)
            }
            let usableNow = try await baseNeed(
                agentId: agentId,
                settings: RunImageSettings(
                    image: values.image, maxAgeDays: values.maxAgeDays, autoRebuild: false))
            guard usableNow == .none else { throw error }
            progress(
                "The base image build did not finish, so the run uses the base image it has: "
                    + error.message)
        }
        return true
    }
}

// MARK: Configuration

/// `RunConfigResolver` behind `RunConfigResolving` (spec 13.3): the files, the defaults and the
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
        let loaded = snapshot()
        let resolved = try resolver.resolve(
            loaded, projectFolder: projectFolder, runOverrides: Self.overrides(request))
        let config = resolved.config
        let run = config.run
        let profileName = run.vm?.profile ?? "standard"
        let profile = config.tree["vm"]?["profiles"]?[profileName]
        let memory = run.vm?.memory ?? profile?["memory"]?.string
        let memoryBytes = try Self.bytes(of: memory, limit: memoryLimit) ?? (8 << 30)
        var image = try await imageSettings(projectFolder)
        image.pinnedVersion = request.imageVersion ?? image.pinnedVersion
        image.imageTag = request.imageTag?.rawValue ?? image.imageTag
        var frozen = FrozenRunConfig(
            profile: run.profile?.rawValue ?? "strict",
            filesystemMode: run.filesystem?.mode.flatMap { FilesystemMode(rawValue: $0.rawValue) }
                ?? .isolated,
            guestUser: GuestUser(run.guest?.user ?? "agent"),
            networkMode: run.network?.mode.flatMap { NetworkMode(rawValue: $0.rawValue) }
                ?? .allowlist,
            allowRuleCount: run.network?.allow?.count ?? 0,
            changeApply: run.changes?.apply.flatMap { ChangeApplyMode(rawValue: $0.rawValue) }
                ?? .manual,
            cpus: run.vm?.cpus ?? profile?["cpus"]?.int ?? 4,
            memoryBytes: memoryBytes,
            environment: run.env ?? [:], agentArguments: run.agent?.args ?? [],
            skipPermissions: run.agent?.skipPermissions ?? false,
            vmLocalNames: run.filesystem?.vmLocal ?? CloneWalk.defaultVMLocalNames,
            exclude: run.security?.exclude ?? [], image: image,
            effectiveConfig: try Self.record(config.canonicalJSON),
            configOrigins: try Self.record(config.originsJSON), configHash: config.configHash,
            network: run.network ?? ConfigRun.Network(),
            agentModel: run.agent?.model, agentEffort: run.agent?.effort,
            volumes: run.filesystem?.volumes ?? [],
            // The meaning pass refused every entry that does not parse; none is left to drop.
            ports: (run.ports ?? []).compactMap(PortChecks.parse).map {
                PortForwardEntry(macPort: $0.macPort, guestPort: $0.guestPort)
            },
            mcpAllow: run.agent?.mcp?.allow,
            agentSignIn: run.agent?.signIn,
            agentHookSet: run.agent?.hookSet.flatMap { $0 == "none" ? nil : $0 },
            agentEnabled: Self.agentEnabled(config.tree, agentId: request.agentId),
            mcpWays: Self.mcpWays(config.tree),
            notices: loaded.global.notices + (resolved.project?.notices ?? []))
        frozen.syncFromMac = run.filesystem?.syncFromMac ?? true
        return frozen
    }

    /// `mcp.servers.<name>.way` of an effective tree (amendment C71). A name that is not a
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

    /// `agents.<id>.enabled` of an effective tree (spec 5.16, review F7a S2). The defaults level
    /// sets it true for every built-in agent; an agent is enabled unless its entry says
    /// `enabled: false`.
    static func agentEnabled(_ tree: ConfigNode, agentId: String) -> Bool {
        tree["agents"]?[agentId]?["enabled"]?.bool != false
    }

    /// Spec is silent on the unit: `GB` and `GiB` both mean 2^30 bytes here, as `vm.memory`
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

    /// Level 6 of the fold (spec 13.3), shaped like the effective tree. Every value carries a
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
                // Wave 13 ruling M1: the ports of this run replace the project's.
                ("ports", list(request.ports)),
                section(
                    "filesystem",
                    [
                        ("mode", request.filesystemMode.map { node(.string($0.rawValue)) }),
                        // Ruling L5: the Run level's list replaces the Project's.
                        (
                            "volumes",
                            request.volumes.map { node(.sequence($0.map { node(.string($0)) })) }
                        ),
                    ]),
                // Ruling L3, amendment C37: the model and effort of this run only.
                section(
                    "agent",
                    [
                        ("model", request.model.map { node(.string($0)) }),
                        ("effort", request.effort.map { node(.string($0)) }),
                        // Wave 14 ruling N6: the sign-in way of this run only.
                        ("signIn", request.signIn.map { node(.string($0)) }),
                        // Amendment C46: the MCP allowlist of this run replaces the Project's.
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
                        // Wave 13 rulings M2 to M4, M7: the firewall and the bypass list of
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
    func bind(vm: VMID, run: RunID)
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
    /// Gives the VM's av-injector a new secret for a slot (premium plan ruling G5).
    public var setCredential: @Sendable (VMID, String, Secret) throws(AviaryError) -> Void = {
        _, _, _ throws(AviaryError) in
        throw AviaryError(.invalidState, message: "The run's network gateway is not running.")
    }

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
        access.setCredential = { vm, slot, secret throws(AviaryError) in
            guard let gateway = network.gateway(for: vm) else {
                throw AviaryError(
                    .invalidState, message: "The run's network gateway is not running.")
            }
            try gateway.push(setCredential: slot, secret: secret)
        }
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

/// The network gateways of runs (M3 plan task 15): the plan, the secrets, the placeholders,
/// the records and the end of each run's gateway.
public final class LiveRunGateways: RunGateways {
    private let plans: GatewayPlans
    private let access: RunGatewayAccess
    private let credentials: CredentialStore
    private let minter: PlaceholderMinter
    private let records: any RunRecordBinding
    private let alerts = Mutex<[RunID: @Sendable (String) -> Void]>([:])
    /// The refresher of each run with a slot read from a link (premium plan ruling G5).
    private let refreshers = Mutex<[RunID: LinkedCredentialRefresher]>([:])
    /// What each run's sign-in ways add to its start (next version plan, F4). No secret.
    private let starts = Mutex<[RunID: RunSignInStart]>([:])
    /// The clock of the refreshers; tests replace it.
    let refreshClock = Mutex(LinkedCredentialRefresher.Clock.live)
    /// The country table `run.network.blockCountries` is read from (plan wave 13).
    private let countryTable: URL
    /// The links of ruling G5 (premium plan): a link way's token is read here at the start.
    private let links: HostKeychainLinks
    /// The sign-in files of F4 (next version plan): a file way's token is read here at the start.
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
            // Wave 14, rulings N5 to N8: the records of the slots, without a secret, for the
            // slots the agent's definition names.
            let named = plan.slots.contains { name in agentCredentials.contains { $0.slot == name }
            }
            let held = named ? try await storedSlots() : [:]
            // F4: the credentials of an agent are alternatives. The rules of the ones the run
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
                // Ruling G5: a link way's slot holds only the marker; the token is read from
                // the item now, without a prompt, and lives only in this run's gateway plan,
                // so it is wiped when the plan goes at the run's end. The VM still gets only
                // the placeholder below. Any other slot that holds the marker is refused.
                let resolved = try RunHostKeychain.resolve(
                    way?.choice, slot: slot.rawValue, stored: readSecret, links: links,
                    files: hostFiles)
                let secret = resolved.secret
                // The token of a link lives a few hours: the refresher reads it again before
                // it ends (A4-R2). The gateway's slot is the rule's credential name.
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
                // F4: Codex's sign-in file in the VM. Its access token is the placeholder in the
                // form of a JWT, and the gateway is given that whole text as the placeholder.
                let codexFile = way?.choice.fileSource?.item.path == "~/.codex/auth.json"
                if codexFile {
                    placeholder = RunCodexSignInFile.accessPlaceholder(minted: placeholder)
                    start.homeFiles.append(
                        RunCodexSignInFile.homeFile(
                            accessToken: placeholder, account: resolved.account, now: Date()))
                }
                switch stored.kind {
                case .header(let header, let format):
                    // Ruling N8: the gateway's slot stays the rule's credential name.
                    made.append(
                        GatewayCredential(
                            slot: name, kind: .header, header: header.lowercased(),
                            prefix: stored.kind.formatPrefix, placeholder: placeholder,
                            secret: secret))
                    if let way {
                        // Only the chosen way's variable carries the placeholder. A sign-in file
                        // way gives it in the file only.
                        if !codexFile { environment[way.choice.environment] = placeholder }
                    } else if let variable = agentCredentials.first(where: { $0.slot == name })?
                        .environment(header: header, format: format)
                    {
                        // Spec is silent on a slot the agent definition does not name: no
                        // variable carries its placeholder.
                        environment[variable] = placeholder
                    }
                case .basicAuth:
                    made.append(
                        GatewayCredential(
                            slot: name, kind: .basic, placeholder: placeholder, secret: secret))
                }
            }
            // Amendment C71: the headers of the copied MCP servers, read from the Mac's files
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
                onAttached: { [records] vm in records.bind(vm: vm, run: run) },
                onStopped: handlers.stopped)
            entry.modeRules = plan.modeRules
            entry.blockRanges = blockRanges
            entry.bypass = plan.bypass
            try plans.register(entry, for: owner)
            starts.withLock { $0[run] = start }
        } catch {
            minter.release(run: run.rawValue)
            throw error
        }
        alerts.withLock { $0[run] = handlers.alert }
        // Only a run with a slot read from a link gets a refresher; `release` cancels it. The
        // plan entry's start token is never sent again, so a push need not update it: the
        // entry is claimed once and its credentials are emptied then (`GatewayPlans.claim`,
        // VM/GatewayPlans.swift:159-162), so the gateway cannot start a second time in one run.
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
        // Spec is silent on an agent with several credentials: a way id of another of the
        // agent's credentials leaves this one to ruling N7; an id no credential names is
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

    /// The agent's credential slots the run does not sign in with (next version plan, F4). An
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

    /// The records that have a secret, by slot name. Spec is silent on a record without its
    /// secret: it is not a credential, so it counts as empty.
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
        // Review S1: a rule added live (an access answer) is held to the same credential limits
        // as the rules of the start.
        try AgentRules.checkCredentialSchema(allowRule, where: "The rule \(allowRule.id)")
        try access.push(vm, allowRule)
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
        let vm = plans.remove(.run(run))
        minter.release(run: run.rawValue)
        if let vm {
            await records.unbind(vm: vm)
            await access.stop(vm)
        }
    }

    /// Ruling G5, C8: an alert blocked a request; the run gets a note and goes on. The note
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

// MARK: Lifecycle events (M5 ruling E5)

extension GRDB.Database {
    /// The lifecycle event of a move of run `id`, or nil for a state that has none (Queued and
    /// Starting). Source `host.vm`, trust `host`. The exit code and the failure reason are read
    /// from the row, which the coordinator fills before the move.
    ///
    /// Spec is silent: the event of a move to Failed carries the reason, and the event of a move
    /// to Completed carries the exit code, when the row has them.
    fileprivate func lifecycleEvent(
        _ id: RunID, from: RunState?, to state: RunState, at time: EpochMicroseconds
    ) throws -> Event? {
        var status = EventStatus.ok
        let summary: String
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
        case .interrupted:
            summary = "Run interrupted"
        }
        return Event(
            runId: id, id: 0, ts: time, kind: .lifecycle, source: .hostVM, trust: .host,
            summary: Event.truncatedSummary(summary), status: status,
            attrs: .object(["state": .string(state.rawValue)]))
    }
}
