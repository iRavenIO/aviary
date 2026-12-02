import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Darwin
import Foundation
import GRDB

// The live conformances of the run coordinator's parts. Every root is a parameter. Nothing here
// asks for the real home folder or the real data folder; the daemon passes them in (task 14).

// MARK: Records

/// The `runs` table behind `RunRecords`.
public struct StoredRunRecords: RunRecords {
    private let database: AviaryDatabase

    public init(database: AviaryDatabase) {
        self.database = database
    }

    public func insert(_ run: Run) async throws(AviaryError) {
        try await write { try $0.insertRun(run) }
    }

    public func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?
    ) async throws(AviaryError) {
        try await write {
            try $0.updateRunState(id: id, to: state, startedAt: startedAt, endedAt: endedAt)
        }
    }

    public func setVM(_ id: RunID, vm: VMID) async throws(AviaryError) {
        try await write { try $0.setRunVM(id: id, vmId: vm) }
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

    public func setFailure(_ id: RunID, reason: String) async throws(AviaryError) {
        let data = try? JSONEncoder().encode(RecordJSON.object(["failureReason": .string(reason)]))
        let text = data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        try await write {
            try $0.execute(
                sql: "UPDATE runs SET stats = ? WHERE id = ?", arguments: [text, id.rawValue])
        }
    }

    public func touchProject(_ id: String, at time: EpochMicroseconds) async throws(AviaryError) {
        try await write { try $0.touchProject(id: id, lastRunAt: time) }
    }

    public func activeRuns() async throws(AviaryError) -> [Run] {
        try await read { try $0.activeRuns() }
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
}

/// The workspace of a run, made by the task 9 engine on the real files.
public struct LiveRunWorkspaces: RunWorkspaces {
    private let data: DataFolder
    private let forbidden: ForbiddenFolders
    private let folderProbe: @Sendable (String) throws(AviaryError) -> Void

    /// The saved agent state below the data folder (plan ruling T15).
    public var agentStates: AgentStateStore? { AgentStateStore(storageRoot: data.root.path) }

    /// - Parameters:
    ///   - folderProbe: the check that the daemon can read a project root (plan ruling T6).
    ///     The default reads the folder's first entries; a test passes a fake.
    public init(
        data: DataFolder, forbidden: ForbiddenFolders,
        folderProbe: (@Sendable (String) throws(AviaryError) -> Void)? = nil
    ) {
        self.data = data
        self.forbidden = forbidden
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
                return RunWorkspaceOutcome(
                    vmLocalFolders: Self.vmLocalFolders(
                        names: config.vmLocalNames, skipped: outcome.baseline.skippedVMLocal),
                    excludedCount: outcome.excluded.count,
                    gitDataRemoved: outcome.git.gitData == .removed,
                    trackedExcludedWarning: outcome.trackedExcluded.warning)
            }.value
        }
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

    public func discardVMFolder(_ vm: VMID) async throws(AviaryError) {
        try Self.mapped { try DiskOps.deleteFolder(at: data.vmFolder(vm)) }
    }

    public func discardRunFolder(_ run: RunID) async throws(AviaryError) {
        // Never delete a workspace that was moved out already.
        guard movedWorkspace(run: run) == nil else { return }
        try DiskOps.deleteFolder(at: data.runFolder(run))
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
public struct LiveRunVMHost: RunVMHost {
    private let manager: VMManager

    public init(manager: VMManager) {
        self.manager = manager
    }

    public func start(_ request: RunVMStart) async throws(AviaryError) -> RunVMHandle {
        // `keepVM` keeps the VM's folder after it stops. The manager would delete the share
        // with it, and the workspace has to move out first. The coordinator deletes the folder
        // itself when it is done.
        let started = try await manager.start(
            VMStartRequest(
                role: .run, imageId: request.image.id, sourceDisk: request.image.disk,
                cpuCount: request.cpus, memorySize: request.memoryBytes, keepVM: true,
                runId: request.runId, share: request.share))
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
            recordingStopped: handler)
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

    public init(load: @escaping @Sendable (String) throws(AviaryError) -> AgentDefinition) {
        self.load = load
    }

    public func launch(agentId: String) throws(AviaryError) -> RunAgentLaunch {
        let definition = try load(agentId)
        return RunAgentLaunch(
            displayName: definition.name, argv: definition.launchArgv,
            persist: definition.persist)
    }
}

// MARK: Images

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

    /// - Parameters:
    ///   - build: builds the project's image: project id, agent id, whether to start a build,
    ///     and the progress sink. It returns when the build has ended.
    public init(
        store: ImageStore, database: AviaryDatabase, guest: GuestBinary,
        build:
            @escaping @Sendable (
                String, String, Bool, @escaping @Sendable (String) -> Void
            ) async throws(AviaryError) -> Void,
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
        self.now = now
        self.sleep = sleep
        self.pollInterval = pollInterval
    }

    public func choose(
        projectId: String, agentId: String, settings values: RunImageSettings
    ) async throws(AviaryError) -> RunImageDecision {
        if let pin = values.pinnedVersion {
            return try await pinned(projectId: projectId, agentId: agentId, version: pin)
        }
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

    public func buildAndWait(
        projectId: String, agentId: String, settings: RunImageSettings, startBuild: Bool,
        progress: @escaping @Sendable (String) -> Void
    ) async throws(AviaryError) -> RunImage {
        if startBuild {
            try await build(projectId, agentId, true, progress)
        }
        while true {
            switch try await choose(projectId: projectId, agentId: agentId, settings: settings) {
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
        let resolved = try resolver.resolve(
            snapshot(), projectFolder: projectFolder, runOverrides: Self.overrides(request))
        let config = resolved.config
        let run = config.run
        let profileName = run.vm?.profile ?? "standard"
        let profile = config.tree["vm"]?["profiles"]?[profileName]
        let memory = run.vm?.memory ?? profile?["memory"]?.string
        let memoryBytes = try Self.bytes(of: memory, limit: memoryLimit) ?? (8 << 30)
        var image = try await imageSettings(projectFolder)
        image.pinnedVersion = request.imageVersion ?? image.pinnedVersion
        return FrozenRunConfig(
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
            vmLocalNames: run.filesystem?.vmLocal ?? CloneWalk.defaultVMLocalNames,
            exclude: run.security?.exclude ?? [], image: image,
            effectiveConfig: try Self.record(config.canonicalJSON),
            configOrigins: try Self.record(config.originsJSON), configHash: config.configHash)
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
        let run = section(
            "run",
            [
                ("profile", request.profile.map { node(.string($0)) }),
                section(
                    "filesystem",
                    [("mode", request.filesystemMode.map { node(.string($0.rawValue)) })]),
                section("guest", [("user", request.guestUser.map { node(.string($0.name)) })]),
                section(
                    "network",
                    [
                        ("mode", request.networkMode.map { node(.string($0.rawValue)) }),
                        (
                            "allow",
                            request.allow.map { node(.sequence($0.map { node(.string($0)) })) }
                        ),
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
