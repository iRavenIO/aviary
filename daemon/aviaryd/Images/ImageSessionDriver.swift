import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Darwin
import Foundation
import Synchronization

// Image sessions: a build VM in which a person
// prepares a golden image (code name custom image) by hand, through a root shell.
//
// A session holds the build queue's turn from its start to its end, so only one runs at a time
// and builds wait. It boots a clone of the base (New) or of a golden image (Edit) with the Small
// profile, the build network of the project, and an isolated copy of the project on the share
// (`vms/<vm-id>/share/`), which the guest mounts at the project's path. Nothing of the copy goes
// back to the project.
//
// Create: free space, the version limit and the tag first; then every shell closes and the guest
// runs `cleanImage` in session kind: it unmounts the copy, removes the mount point, runs its
// clean (which fails when the project path still exists in the image) and the session check. A
// privilege fault refuses Create for good. Found credential files refuse it unless the request
// says the person saw them. Then the manifest, the power-off, the share is deleted, the disk is
// hashed and the store installs and seals it with the version of 1.5.
//
// A session ends, its VM stopped and its disk and share deleted, on Cancel, after the idle limit
// with no shell input, when its VM stops, and when the daemon stops (`endAll`). A session lives
// only in this process: it has no `image_builds` row, so after a daemon death the restart sweep
// of `images/.building/` (`BuildDriver.sweepBuildFolders`) deletes its folder.

// MARK: VM and workspace

/// One running image session VM, as the driver talks to it.
public protocol ImageSessionVM: BuildVMSession {
    /// Opens one root shell in the guest (port 1019) with the resize as its first frame.
    func openShell(rows: Int, columns: Int) async throws(AviaryError) -> any GuestConnection
}

/// What starts image session VMs. `VMManagerSessionHost` in the daemon; a fake in tests.
public protocol ImageSessionHost: Sendable {
    func startSessionVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any ImageSessionVM
}

/// The project copy of a session. The daemon wires a copy with the
/// rules of a run's workspace (`SessionCopy`); a fake in tests.
public protocol ImageSessionWorkspace: Sendable {
    /// Opens the project root to share. The VM manager checks its identity just before it shares
    /// `vms/<vm-id>/share/`.
    func share(projectRoot: String) async throws(AviaryError) -> any VerifiedShareFolder
    /// Copies the project `share` opened into `vms/<vm>/share/workspace` once the VM has
    /// started, through the build folder of `session` (never `runs/`).
    func copy(_ project: any VerifiedShareFolder, session: BuildID, into vm: VMID)
        async throws(AviaryError)
    /// Lets go of the project root `share` opened, once the copy is made or the start failed.
    func release(_ project: any VerifiedShareFolder)
}

extension ImageSessionWorkspace {
    public func release(_ project: any VerifiedShareFolder) {}
}

/// The real host: the VM manager.
public struct VMManagerSessionHost: ImageSessionHost {
    public let manager: VMManager

    public init(manager: VMManager) {
        self.manager = manager
    }

    public func startSessionVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any ImageSessionVM
    {
        guard request.role == .imageSession else {
            throw AviaryError(.internal, message: "An image session needs a session VM.")
        }
        let vm = try await manager.start(request, sinks: sinks)
        return ManagedSessionVM(build: ManagedBuildVM(manager: manager, vm: vm), vm: vm)
    }
}

/// A session VM of the VM manager: a build VM with shells.
final class ManagedSessionVM: ImageSessionVM {
    let build: ManagedBuildVM
    let vm: StartedVM

    init(build: ManagedBuildVM, vm: StartedVM) {
        self.build = build
        self.vm = vm
    }

    var vmID: VMID { build.vmID }
    var disk: URL { build.disk }
    var inbound: AsyncStream<GuestControlMessage> { build.inbound }
    func waitForHello() async throws(AviaryError) -> GuestHello { try await build.waitForHello() }
    func send(_ message: HostControlMessage) async throws(AviaryError) {
        try await build.send(message)
    }
    func powerOff() async -> BuildVMStop { await build.powerOff() }
    func stop() async -> String? { await build.stop() }
    func pausedTime() async -> Duration { await build.pausedTime() }
    func stopFault() async -> String? { await build.stopFault() }
    func openShell(rows: Int, columns: Int) async throws(AviaryError) -> any GuestConnection {
        try await vm.channels.openShell(rows: rows, columns: columns)
    }
}

// MARK: Plan

/// What one session starts from, resolved by the daemon (project, base, network).
public struct ImageSessionPlan: Sendable {
    /// The registered project and its canonical root, from `CustomImageStore.resolveProject`.
    public var project: CustomImageProject
    public var agentId: String
    public var mode: CustomImageVersionMode
    /// The golden image an Edit starts from; nil for New.
    public var source: CustomImage?
    /// The base the series came from (`custom_images.baseImageId`).
    public var baseImageId: String
    /// The image the VM clones: the base (New) or `.custom(source.id)` (Edit).
    public var startImage: AnyImageID
    /// The RAW disk the VM clones.
    public var sourceDisk: URL
    /// The tag of the new version. An Edit keeps the tag of its series.
    public var tag: String?
    /// What the session VM's gateway enforces: the project's `image.build.network`.
    public var network: BuildNetworkPolicy
    public var guestVersion: String
    public var agentVersion: String

    public init(
        project: CustomImageProject, agentId: String, mode: CustomImageVersionMode,
        source: CustomImage?, baseImageId: String, startImage: AnyImageID, sourceDisk: URL,
        tag: String?, network: BuildNetworkPolicy, guestVersion: String, agentVersion: String
    ) {
        self.project = project
        self.agentId = agentId
        self.mode = mode
        self.source = source
        self.baseImageId = baseImageId
        self.startImage = startImage
        self.sourceDisk = sourceDisk
        self.tag = tag
        self.network = network
        self.guestVersion = guestVersion
        self.agentVersion = agentVersion
    }
}

/// The manifest of a golden image: `images/custom/<id>/manifest.json` and the row's `manifest`.
// `ImageManifest` takes `img_` and `base_` ids only and a config hash a golden
// image does not have, so a golden image has a manifest of its own with the same packages.
struct CustomImageManifest: Codable, Sendable, Equatable {
    var id: String
    var version: String
    var digest: String
    var baseImageId: String
    var sourceImageId: String?
    var projectPath: String
    var agentId: String
    var builtAt: EpochMicroseconds
    var buildId: String
    var guestVersion: String
    var agentVersion: String
    var packages: ImageManifest.Packages
    var setuid: [ImageManifest.SetuidFile]

    static let fileName = "manifest.json"

    func encoded() throws(AviaryError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(self)
        } catch {
            throw AviaryError(.internal, message: "The golden image manifest: \(error)")
        }
    }
}

// MARK: Driver

/// Runs image sessions: start, status, shells, Create, Cancel, the idle limit.
public final class ImageSessionDriver: Sendable {
    /// A session ends after 2 hours with no shell input.
    public static let idleLimit: Duration = .seconds(7_200)
    /// How long the host waits for `ready`, `sessionCleaned` and the manifest.
    public static let answerTimeout = BuildDriver.messageAnswerTimeout
    /// How many ended sessions keep their status for `status`.
    static let endedKept = 32

    let folder: DataFolder
    let store: CustomImageStore
    let host: any ImageSessionHost
    let workspace: any ImageSessionWorkspace
    let queue: BuildQueue
    let gateways: any BuildGateways
    let freeBytes: @Sendable () throws(AviaryError) -> UInt64
    let clock: any TelemetryClock
    let wallClock: @Sendable () -> EpochMicroseconds
    let idleLimit: Duration
    let newBuildID: @Sendable () -> BuildID
    let newImageID: @Sendable () -> CustomImageID
    let notes: @Sendable (String) -> Void
    let sessions: (any TaskExecutor)?

    private struct Registry {
        var sessions: [BuildID: Session] = [:]
        var ended: [BuildID] = []
    }

    private let registry = Mutex(Registry())

    /// - Parameters:
    ///   - queue: the build queue the build driver uses, so a session and builds take turns.
    ///   - freeBytes: the free space of the data folder's volume.
    ///   - clock: the clock of the idle limit and the answer deadlines.
    ///   - sessions: where a session runs, for a test whose gateway blocks. nil: on the shared threads.
    public init(
        folder: DataFolder, store: CustomImageStore, host: any ImageSessionHost,
        workspace: any ImageSessionWorkspace, queue: BuildQueue,
        gateways: any BuildGateways = NoBuildGateways(),
        freeBytes: (@Sendable () throws(AviaryError) -> UInt64)? = nil,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        wallClock: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        idleLimit: Duration = ImageSessionDriver.idleLimit,
        newBuildID: @escaping @Sendable () -> BuildID = { BuildID(generator: ULIDGenerator()) },
        newImageID: @escaping @Sendable () -> CustomImageID = {
            CustomImageID(generator: ULIDGenerator())
        },
        notes: @escaping @Sendable (String) -> Void = { _ in },
        sessions: (any TaskExecutor)? = nil
    ) {
        self.sessions = sessions
        self.folder = folder
        self.store = store
        self.host = host
        self.workspace = workspace
        self.queue = queue
        self.gateways = gateways
        if let freeBytes {
            self.freeBytes = freeBytes
        } else {
            let root = folder.root
            @Sendable func volumeFreeBytes() throws(AviaryError) -> UInt64 {
                try FreeSpace.freeBytes(at: root)
            }
            self.freeBytes = volumeFreeBytes
        }
        self.clock = clock
        self.wallClock = wallClock
        self.idleLimit = idleLimit
        self.newBuildID = newBuildID
        self.newImageID = newImageID
        self.notes = notes
    }

    // MARK: Start

    /// Checks the plan, the free space and that no other session is open, then starts
    /// the session in the background and returns its id. The session waits for the build queue's
    /// turn while a build runs.
    public func start(_ plan: ImageSessionPlan) async throws(AviaryError) -> BuildID {
        try await check(plan)
        if plan.mode == .new, let tag = plan.tag {
            try await store.checkTagFree(tag, projectId: plan.project.id, agentId: plan.agentId)
        }
        try FreeSpace.checkBuild(freeBytes: try freeBytes())
        let id = newBuildID()
        let session = Session(id: id, plan: plan, now: clock.now())
        let open = registry.withLock { registry -> Bool in
            if registry.sessions.values.contains(where: { !$0.isEnded }) { return true }
            registry.sessions[id] = session
            return false
        }
        if open {
            throw AviaryError(
                .conflict,
                message: "An image session is open already. Create its golden image or cancel "
                    + "it first.")
        }
        let task = Task(executorPreference: sessions) { await self.run(session) }
        session.set(task: task)
        return id
    }

    /// The checks of a plan the daemon resolved, made again here: the daemon trusts no client.
    private func check(_ plan: ImageSessionPlan) async throws(AviaryError) {
        try CustomImageLimits.checkAgentId(plan.agentId)
        if let tag = plan.tag { _ = try CustomImageTag.parse(tag) }
        guard CustomImageStore.canonicalPath(plan.project.path) == plan.project.path else {
            throw AviaryError(
                .invalidState, message: "The project folder is not its canonical path.")
        }
        // The mount path must be one the guest takes; refused before any work.
        let configure = HostControlMessage.configureSession(
            ConfigureSession(
                mountPath: plan.project.path, caCertificate: "",
                idleSeconds: Self.idleSeconds(idleLimit)))
        if let refusal = BuildDriver.limitRefusal(configure) {
            throw AviaryError(.invalidState, message: refusal)
        }
        switch (plan.mode, plan.source, plan.startImage) {
        case (.new, nil, .base):
            return
        case (.edit, let source?, .custom(let started)):
            guard started == source.id, source.projectId == plan.project.id,
                source.agentId == plan.agentId, source.projectPath == plan.project.path,
                source.state == .ready
            else {
                throw AviaryError(
                    .invalidState,
                    message: "The golden image to edit belongs to another project or agent.")
            }
            guard store.hasDisk(source), try store.disk(of: source) == plan.sourceDisk else {
                throw AviaryError(
                    .invalidState, message: "The golden image to edit has no disk in its folder.")
            }
            if let tag = plan.tag, tag != source.tag {
                throw AviaryError(
                    .invalidState,
                    message: "An edit keeps the tag of its series. Rename the tag instead.")
            }
        default:
            throw AviaryError(
                .invalidState, message: "Edit needs a golden image to start from; New takes none.")
        }
    }

    static func idleSeconds(_ limit: Duration) -> Int {
        let seconds = Int(limit.components.seconds)
        return min(
            max(seconds, GuestLimits.sessionIdleSeconds.lowerBound),
            GuestLimits.sessionIdleSeconds.upperBound)
    }

    /// The queue's turn, the network, the VM, the copy, hello and `configureSession`.
    private func run(_ session: Session) async {
        guard await queue.acquire() else {
            await end(session, .failed, "The image session was cancelled before it started.")
            return
        }
        guard session.hold(queue: true) else {
            await queue.release()
            return
        }
        let plan = session.plan
        let id = session.id
        var opened: (any VerifiedShareFolder)?
        defer { if let opened { workspace.release(opened) } }
        do throws(AviaryError) {
            try FreeSpace.checkBuild(freeBytes: try freeBytes())
            try gateways.register(plan.network, build: id)
            // A session that ended between the register and the mark did not release the plan,
            // since `end` saw no mark: it is released here.
            guard session.markRegistered() else {
                await gateways.release(build: id)
                return
            }
            let share = try await workspace.share(projectRoot: plan.project.path)
            opened = share
            let profile = BuildVMProfile.small
            let request = VMStartRequest(
                role: .imageSession, imageId: plan.startImage, sourceDisk: plan.sourceDisk,
                buildId: id, rosetta: false, cpuCount: profile.cpus,
                memorySize: profile.memoryBytes, profile: profile.record, share: share)
            let answers = GuestAnswers(clock: clock)
            let sinks = VMSinks(
                guest: GuestChannelHandlers(notice: { notice in
                    if case .answersLost(let lost) = notice { answers.lose(lost) }
                }))
            let vm = try await host.startSessionVM(request, sinks: sinks)
            guard session.adopt(vm, answers: answers) else {
                await cleanUpLate(vm, session)
                return
            }
            let pump = Task {
                for await message in vm.inbound { answers.put(message) }
                answers.finish()
                await self.vmEnded(session)
            }
            session.set(pump: pump)
            try await workspace.copy(share, session: id, into: vm.vmID)
            workspace.release(share)
            opened = nil
            let hello = try await vm.waitForHello()
            guard hello.protocolNumber >= GuestProtocol.firstImageSessionProtocol else {
                throw AviaryError(
                    .invalidState,
                    message: "The guest in this image is too old for an image session. Build "
                        + "the base image again.")
            }
            let certificate = try gateways.caCertificate(build: id) ?? ""
            try await send(
                .configureSession(
                    ConfigureSession(
                        mountPath: plan.project.path, caCertificate: certificate,
                        idleSeconds: Self.idleSeconds(idleLimit))), vm)
            _ = try await answer(answers) { (message) throws(AviaryError) -> Bool? in
                switch message {
                case .ready: return true
                case .status(let status) where status.state == "configureFailed":
                    throw AviaryError(
                        .invalidState, message: "The guest could not set up the image session.")
                default: return nil
                }
            }
        } catch {
            await end(session, .failed, error.message)
            return
        }
        guard session.becomeReady(now: clock.now()) else { return }
        let idle = Task { await self.watchIdle(session) }
        session.set(idle: idle)
    }

    /// A VM that started after the session ended: it stops, and its folders go.
    private func cleanUpLate(_ vm: any ImageSessionVM, _ session: Session) async {
        _ = await vm.stop()
        deleteFolders(of: session, vm: vm.vmID)
    }

    // MARK: Status

    /// The state of session `id`. Throws `notFound` for an id no session of this daemon has.
    public func status(_ id: BuildID) throws(AviaryError) -> ImageSessionStatusReply {
        try session(id).status
    }

    /// True while an open session clones golden image `id` (an Edit), so a Delete waits.
    public func isSourceInUse(_ id: CustomImageID) -> Bool {
        registry.withLock { registry in
            registry.sessions.values.contains { !$0.isEnded && $0.plan.source?.id == id }
        }
    }

    private func session(_ id: BuildID) throws(AviaryError) -> Session {
        guard let session = registry.withLock({ $0.sessions[id] }) else {
            throw AviaryError(.notFound, message: "No image session has the id \(id.rawValue).")
        }
        return session
    }

    // MARK: Shells

    /// Opens one root shell in a ready session. Refused for an unknown id, a session that is not
    /// ready or was cleaned for Create, and for a size outside `ShellLimits`. Each frame from the
    /// client counts as input for the idle limit.
    public func openShell(_ id: BuildID, rows: Int, columns: Int) async throws(AviaryError)
        -> FileHandle
    {
        try CustomImageLimits.checkShellSize(rows: rows, columns: columns)
        let session = try session(id)
        let vm = try session.vmForShell()
        let guest = try await vm.openShell(rows: rows, columns: columns)
        let clock = self.clock
        let (relay, client) = try ShellRelay.open(
            guest: guest, clock: clock, beforeInput: { session.touch(clock.now()) })
        guard session.keep(relay) else {
            relay.close()
            throw AviaryError(.invalidState, message: "The image session has ended.")
        }
        session.touch(clock.now())
        return client
    }

    // MARK: Create

    /// Seals the session's disk as a new golden image. Returns the found files
    /// without sealing when the guest found credential files and `allowFoundFiles` is false; the
    /// session then stays, and a second Create with the flag goes on. A privilege fault refuses
    /// Create and ends the session.
    public func create(_ id: BuildID, tag: String?, allowFoundFiles: Bool) async throws(AviaryError)
        -> CreateCustomImageReply
    {
        if let tag { _ = try CustomImageTag.parse(tag) }
        let session = try session(id)
        let plan = session.plan
        if plan.mode == .edit, let tag, tag != plan.source?.tag {
            throw AviaryError(
                .invalidState,
                message: "An edit keeps the tag of its series. Rename the tag instead.")
        }
        let (vm, answers) = try session.beginCreate()
        var sealed = false
        defer { if !sealed { session.endCreate() } }
        // Step 1: free space, the version limit and the tag, before anything changes.
        try FreeSpace.checkBuild(freeBytes: try freeBytes())
        let count = try await store.list(projectId: plan.project.id, agentId: plan.agentId).count
        guard count < CustomImage.maxVersionsPerAgent else {
            throw AviaryError(
                .capacity,
                message: "This project and agent already have \(CustomImage.maxVersionsPerAgent) "
                    + "golden images. Delete one before you create another.")
        }
        // A New takes the tag of this Create or of the plan; an Edit keeps its series' tag.
        let finalTag = plan.mode == .edit ? plan.source?.tag : (tag ?? plan.tag)
        if plan.mode == .new, let finalTag {
            try await store.checkTagFree(
                finalTag, projectId: plan.project.id, agentId: plan.agentId)
        }
        // Step 2: shells close, the guest unmounts the copy, cleans and checks.
        let cleaned: SessionCleaned
        if let earlier = session.cleaned {
            cleaned = earlier
        } else {
            session.closeShells()
            do throws(AviaryError) {
                try await send(.cleanImage(CleanImage(projectPath: plan.project.path)), vm)
                cleaned = try await answer(answers) {
                    (message) throws(AviaryError) -> SessionCleaned? in
                    switch message {
                    case .sessionCleaned(let cleaned): return cleaned
                    case .status(let status) where status.state == "cleanFailed":
                        throw AviaryError(
                            .invalidState,
                            message: "The guest could not clean the image, or the project "
                                + "folder is still in it. Nothing was saved.")
                    default: return nil
                    }
                }
            } catch {
                sealed = true
                await end(session, .failed, error.message)
                throw error
            }
            session.set(cleaned: cleaned)
        }
        if let fault = cleaned.privilegeFault {
            sealed = true
            await end(
                session, .failed,
                "The agent user has root rights in the image (\(fault)). Nothing was saved.")
            return CreateCustomImageReply(foundFiles: cleaned.foundFiles, privilegeFault: fault)
        }
        if !cleaned.foundFiles.isEmpty, !allowFoundFiles {
            return CreateCustomImageReply(foundFiles: cleaned.foundFiles)
        }
        // Steps 3 to 5 run where a cancel does not reach.
        sealed = true
        guard session.beginSeal() else {
            throw AviaryError(.invalidState, message: "The image session has ended.")
        }
        let result = await Task { () async -> Result<CreateCustomImageReply, AviaryError> in
            do throws(AviaryError) {
                return .success(
                    try await self.seal(
                        session, vm: vm, answers: answers, tag: finalTag, cleaned: cleaned))
            } catch {
                return .failure(error)
            }
        }.value
        return try result.get()
    }

    private func seal(
        _ session: Session, vm: any ImageSessionVM, answers: GuestAnswers, tag: String?,
        cleaned: SessionCleaned
    ) async throws(AviaryError) -> CreateCustomImageReply {
        let plan = session.plan
        let buildFolder = folder.buildFolder(session.id)
        do throws(AviaryError) {
            try await send(.collectManifest, vm)
            let guest: GuestManifest = try await answer(answers) {
                (message) throws(AviaryError) -> GuestManifest? in
                switch message {
                case .manifest(let manifest): return manifest
                case .status(let status) where status.state == "manifestFailed":
                    throw AviaryError(
                        .invalidState, message: "The guest could not collect the manifest.")
                default: return nil
                }
            }
            guard await vm.powerOff() == .clean else {
                throw AviaryError(
                    .invalidState,
                    message: "The session VM did not power off by itself, so its disk may be "
                        + "incomplete. Nothing was saved.")
            }
            deleteShare(vm.vmID)
            try FreeSpace.checkBuild(freeBytes: try freeBytes())
            let disk = buildFolder.appendingPathComponent(VMManager.diskFileName)
            let digest = try DiskOps.sha256Hex(of: disk)
            let imageId = newImageID()
            let builtAt = wallClock()
            let manifest = CustomImageManifest(
                id: imageId.rawValue, version: "", digest: digest, baseImageId: plan.baseImageId,
                sourceImageId: plan.source?.id.rawValue, projectPath: plan.project.path,
                agentId: plan.agentId, builtAt: builtAt, buildId: session.id.rawValue,
                guestVersion: plan.guestVersion, agentVersion: plan.agentVersion,
                packages: BuildDriver.packages(guest), setuid: BuildDriver.setuid(guest))
            let data = try manifest.encoded()
            do {
                try data.write(
                    to: buildFolder.appendingPathComponent(CustomImageManifest.fileName),
                    options: .atomic)
            } catch {
                throw AviaryError(.internal, message: "Cannot write the manifest: \(error)")
            }
            unlink(buildFolder.appendingPathComponent(VMManager.keepVMMarkerName).path)
            let record: RecordJSON
            do {
                record = try JSONDecoder().decode(RecordJSON.self, from: data)
            } catch {
                throw AviaryError(.internal, message: "The golden image manifest: \(error)")
            }
            let row = CustomImage(
                id: imageId, projectId: plan.project.id, projectPath: plan.project.path,
                agentId: plan.agentId, baseImageId: plan.baseImageId,
                sourceImageId: plan.source?.id, tag: tag, digest: digest,
                sizeBytes: ImageStore.allocatedBytes(of: disk) ?? 0, path: "", createdAt: builtAt,
                buildId: session.id.rawValue, manifest: record)
            let stored = try await store.install(
                buildFolder: buildFolder, row: row, mode: plan.mode,
                sourceMinor: plan.source?.minor)
            await end(session, .done, nil, imageId: stored.id)
            return CreateCustomImageReply(
                imageId: stored.id, version: stored.versionText, foundFiles: cleaned.foundFiles)
        } catch {
            await end(session, .failed, error.message)
            throw error
        }
    }

    // MARK: Cancel and end

    /// Ends session `id`: the VM stops, its disk and share are deleted, nothing is saved.
    /// Refused while its golden image is being sealed.
    public func cancel(_ id: BuildID) async throws(AviaryError) {
        let session = try session(id)
        guard !session.isSealing else {
            throw AviaryError(
                .invalidState, message: "The golden image is being saved. Wait for it to end.")
        }
        await end(
            session, .failed, "The image session was cancelled. Nothing was saved.",
            unlessSealing: true)
        guard session.isEnded else {
            throw AviaryError(
                .invalidState, message: "The golden image is being saved. Wait for it to end.")
        }
    }

    /// Ends every open session: the daemon stops. A session whose golden image is
    /// being sealed is not stopped: its seal ends it (installed or failed), and this waits for
    /// that end, so no folder is deleted and no queue turn goes back under a running seal.
    public func endAll() async {
        let open = registry.withLock { $0.sessions.values.filter { !$0.isEnded } }
        for session in open {
            await end(
                session, .failed, "The image session ended because aviaryd stopped.",
                unlessSealing: true)
            await session.untilFinished()
        }
    }

    /// The VM's channels closed while the session was open.
    private func vmEnded(_ session: Session) async {
        guard !session.isEnded, !session.isSealing else { return }
        await end(session, .failed, "The session VM stopped. Nothing was saved.")
    }

    /// Ends the session after `idleLimit` with no shell input; not while it is being sealed.
    private func watchIdle(_ session: Session) async {
        while !Task.isCancelled, !session.isEnded {
            let quiet = clock.now() - session.lastInput
            if quiet >= idleLimit, !session.isSealing {
                await end(
                    session, .failed,
                    "The image session ended after 2 hours with no shell input. Nothing was "
                        + "saved.")
                return
            }
            do {
                try await clock.sleep(for: max(idleLimit - quiet, .seconds(1)))
            } catch {
                return
            }
        }
    }

    /// Ends `session` once, where a cancel does not reach: shells close, the VM stops, the share
    /// and the build folder are deleted, the network plan and the queue's turn go back. With
    /// `unlessSealing` a session that is being sealed is left to its seal.
    private func end(
        _ session: Session, _ state: ImageSessionState, _ message: String?,
        imageId: CustomImageID? = nil, unlessSealing: Bool = false
    ) async {
        await Task {
            guard
                let ended = session.end(
                    state, message: message, imageId: imageId, unlessSealing: unlessSealing)
            else {
                return
            }
            defer { session.finish() }
            for relay in ended.relays { relay.close() }
            ended.startup?.cancel()
            ended.idle?.cancel()
            if let vm = ended.vm { _ = await vm.stop() }
            self.deleteFolders(of: session, vm: ended.vm?.vmID)
            if ended.registered { await self.gateways.release(build: session.id) }
            if ended.holdsQueue { await self.queue.release() }
            self.registry.withLock { registry in
                registry.ended.append(session.id)
                while registry.ended.count > Self.endedKept {
                    registry.sessions[registry.ended.removeFirst()] = nil
                }
            }
        }.value
    }

    private func deleteFolders(of session: Session, vm: VMID?) {
        if let vm { deleteShare(vm) }
        do {
            try DiskOps.deleteFolder(at: folder.buildFolder(session.id))
        } catch {
            notes("The folder of image session \(session.id.rawValue) stays: \(error.message)")
        }
    }

    private func deleteShare(_ vm: VMID) {
        do {
            try DiskOps.deleteFolder(at: try folder.shareFolder(vm), inside: folder.root)
        } catch {
            notes("The share of image session VM \(vm.rawValue) stays: \(error)")
        }
    }

    // MARK: Guest messages

    private func send(_ message: HostControlMessage, _ vm: any ImageSessionVM)
        async throws(AviaryError)
    {
        if let refusal = BuildDriver.limitRefusal(message) {
            throw AviaryError(.invalidState, message: refusal)
        }
        do {
            try await vm.send(message)
        } catch {
            throw AviaryError(
                .invalidState, message: "The guest could not be reached: \(error.message)")
        }
    }

    /// Waits for the answer `match` accepts (non-nil). `match` throws for a refusing answer.
    private func answer<T>(
        _ answers: GuestAnswers,
        _ match: (GuestControlMessage) throws(AviaryError) -> T?
    ) async throws(AviaryError) -> T {
        let deadline = clock.now() + Self.answerTimeout
        while true {
            switch await answers.next(timeout: deadline - clock.now()) {
            case .message(let message):
                if let value = try match(message) { return value }
            case .ended:
                throw AviaryError(
                    .invalidState, message: "The session VM stopped before it answered.")
            case .answersLost:
                throw AviaryError(
                    .invalidState,
                    message: "An answer of the guest was lost, so its result is not known.")
            case .timedOut:
                throw AviaryError(
                    .invalidState,
                    message: "No answer came within \(BuildDriver.describe(Self.answerTimeout)).")
            case .cancelled:
                throw AviaryError(.invalidState, message: "The image session was cancelled.")
            }
        }
    }
}

// MARK: Session

/// One image session and its state. Every change goes through the lock.
final class Session: Sendable {
    struct Ended {
        var vm: (any ImageSessionVM)?
        var relays: [ShellRelay]
        var startup: Task<Void, Never>?
        var idle: Task<Void, Never>?
        var registered: Bool
        var holdsQueue: Bool
    }

    private struct State {
        var phase: ImageSessionState = .starting
        var message: String?
        var imageId: CustomImageID?
        var cleaned: SessionCleaned?
        var vm: (any ImageSessionVM)?
        var answers: GuestAnswers?
        var relays: [ShellRelay] = []
        var startup: Task<Void, Never>?
        var pump: Task<Void, Never>?
        var idle: Task<Void, Never>?
        var lastInput: Duration
        var registered = false
        var holdsQueue = false
        var creating = false
        var sealing = false
        var ended = false
        /// The end's clean-up is done.
        var finished = false
        var finishWaiters: [CheckedContinuation<Void, Never>] = []
    }

    let id: BuildID
    let plan: ImageSessionPlan
    private let state: Mutex<State>

    init(id: BuildID, plan: ImageSessionPlan, now: Duration) {
        self.id = id
        self.plan = plan
        state = Mutex(State(lastInput: now))
    }

    var isEnded: Bool { state.withLock { $0.ended } }
    var isSealing: Bool { state.withLock { $0.sealing } }
    var lastInput: Duration { state.withLock { $0.lastInput } }
    var cleaned: SessionCleaned? { state.withLock { $0.cleaned } }

    var status: ImageSessionStatusReply {
        state.withLock { state in
            ImageSessionStatusReply(
                state: state.phase, message: state.message,
                foundFiles: state.cleaned?.foundFiles ?? [],
                privilegeFault: state.cleaned?.privilegeFault, imageId: state.imageId)
        }
    }

    func set(task: Task<Void, Never>) {
        let late = state.withLock { state -> Bool in
            state.startup = task
            return state.ended
        }
        if late { task.cancel() }
    }

    func set(pump: Task<Void, Never>) { state.withLock { $0.pump = pump } }
    func set(idle: Task<Void, Never>) {
        let late = state.withLock { state -> Bool in
            state.idle = idle
            return state.ended
        }
        if late { idle.cancel() }
    }
    func set(cleaned: SessionCleaned) { state.withLock { $0.cleaned = cleaned } }
    func touch(_ now: Duration) { state.withLock { $0.lastInput = now } }

    /// Records the queue's turn. False when the session ended meanwhile: the caller gives it back.
    func hold(queue: Bool) -> Bool {
        state.withLock { state in
            guard !state.ended else { return false }
            state.holdsQueue = queue
            return true
        }
    }

    func markRegistered() -> Bool {
        state.withLock { state in
            state.registered = true
            return !state.ended
        }
    }

    /// Keeps the started VM. False when the session ended meanwhile: the caller stops it.
    func adopt(_ vm: any ImageSessionVM, answers: GuestAnswers) -> Bool {
        state.withLock { state in
            guard !state.ended else { return false }
            state.vm = vm
            state.answers = answers
            return true
        }
    }

    func becomeReady(now: Duration) -> Bool {
        state.withLock { state in
            guard !state.ended else { return false }
            state.phase = .ready
            state.lastInput = now
            return true
        }
    }

    func vmForShell() throws(AviaryError) -> any ImageSessionVM {
        let result = state.withLock { state -> Result<any ImageSessionVM, AviaryError> in
            guard !state.ended, state.phase == .ready, !state.creating, let vm = state.vm else {
                return .failure(
                    AviaryError(.invalidState, message: "The image session is not ready."))
            }
            guard state.cleaned == nil else {
                return .failure(
                    AviaryError(
                        .invalidState,
                        message: "The image session was cleaned for Create. Create the golden "
                            + "image or cancel the session."))
            }
            return .success(vm)
        }
        return try result.get()
    }

    func keep(_ relay: ShellRelay) -> Bool {
        state.withLock { state in
            guard !state.ended, state.cleaned == nil, !state.creating else { return false }
            state.relays.removeAll { $0.hasEnded }
            state.relays.append(relay)
            return true
        }
    }

    func closeShells() {
        let relays = state.withLock { state -> [ShellRelay] in
            defer { state.relays = [] }
            return state.relays
        }
        for relay in relays { relay.close() }
    }

    /// Starts a Create: one at a time, on a ready session only.
    func beginCreate() throws(AviaryError) -> (any ImageSessionVM, GuestAnswers) {
        let result = state.withLock {
            state -> Result<(any ImageSessionVM, GuestAnswers), AviaryError> in
            guard !state.ended, state.phase == .ready, let vm = state.vm,
                let answers = state.answers
            else {
                return .failure(
                    AviaryError(.invalidState, message: "The image session is not ready."))
            }
            guard !state.creating else {
                return .failure(
                    AviaryError(.conflict, message: "A Create of this session runs already."))
            }
            state.creating = true
            state.phase = .sealing
            return .success((vm, answers))
        }
        return try result.get()
    }

    /// A Create that stopped before the seal: the session is ready again.
    func endCreate() {
        state.withLock { state in
            state.creating = false
            if !state.ended { state.phase = .ready }
        }
    }

    /// Marks the seal as running: no cancel, no idle end and no daemon-stop end from here on.
    /// False when the session ended meanwhile.
    func beginSeal() -> Bool {
        state.withLock { state in
            guard !state.ended else { return false }
            state.sealing = true
            return true
        }
    }

    /// Records that the end's clean-up is done and wakes `untilFinished`.
    func finish() {
        let waiters = state.withLock { state in
            state.finished = true
            defer { state.finishWaiters = [] }
            return state.finishWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once the session has ended and its clean-up is done.
    func untilFinished() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let done = state.withLock { state -> Bool in
                if state.finished { return true }
                state.finishWaiters.append(waiter)
                return false
            }
            if done { waiter.resume() }
        }
    }

    /// Ends the session once. Nil when it had ended already, or with `unlessSealing` when it is
    /// being sealed (checked in the same step as the end, so a seal cannot start in between).
    func end(
        _ phase: ImageSessionState, message: String?, imageId: CustomImageID?,
        unlessSealing: Bool = false
    ) -> Ended? {
        state.withLock { state in
            guard !state.ended, !(unlessSealing && state.sealing) else { return nil }
            state.ended = true
            state.phase = phase
            state.message = message
            state.imageId = imageId
            state.creating = false
            state.sealing = false
            let ended = Ended(
                vm: state.vm, relays: state.relays, startup: state.startup, idle: state.idle,
                registered: state.registered, holdsQueue: state.holdsQueue)
            state.relays = []
            state.pump?.cancel()
            return ended
        }
    }
}
