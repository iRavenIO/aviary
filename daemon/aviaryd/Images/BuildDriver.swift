import AviaryConfig
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Darwin
import Foundation
import GRDB
import Synchronization

// The image build driver for v1, shared by Golden Image builds and base image
// builds.
//
// `BuildDriver` runs one `BuildJob`: queue, free space, build VM, `configureBuild`, the numbered
// steps, `collectManifest`, `cleanImage`, `poweroff`, seal, move, activate. What differs between
// a Golden Image and a base image is in the job: the disk it clones, the seed (base builds only),
// the steps, the project path for the clean, and the line of versions it adds to.
// `GoldenImageBuilder` makes the job of a Golden Image; `BaseImages` makes the job
// of a base image.
//
// No boot or heartbeat timeout fails a build on its own: the wait for
// `hello` has no time limit, and "no response from the VM" only goes to the log. The step timeout
// still fails the build. The guest kills a step at its timeout and answers with exit code -1; the
// host gives it `stepAnswerGrace` more and then fails the step itself, since a control channel
// that died mid-step brings no `stepResult`.
//
// A failed, cancelled or interrupted build stops at the failing step, keeps its log, deletes its
// folder (or keeps it 24 hours with `advanced.keepVM`) and changes nothing else. There is no
// automatic retry.

// MARK: Build VMs

/// How a build VM ended after the `poweroff` message.
public enum BuildVMStop: Sendable, Equatable {
    /// The guest powered off by itself within the grace.
    case clean
    /// The VM had to be stopped by the framework: its disk may be incomplete.
    case forced
}

/// One running build VM, as the driver talks to it.
public protocol BuildVMSession: Sendable {
    var vmID: VMID { get }
    /// The VM's disk: `images/.building/<build-id>/disk.raw`.
    var disk: URL { get }
    /// The guest's control answers: `ready`, `status`, `stepResult`, `manifest`. One reader only.
    var inbound: AsyncStream<GuestControlMessage> { get }
    /// Waits for the guest's `hello` with no time limit. Throws when the VM stops first,
    /// the guest's protocol is refused, or the task is cancelled.
    func waitForHello() async throws(AviaryError) -> GuestHello
    func send(_ message: HostControlMessage) async throws(AviaryError)
    /// Has the guest power off: `poweroff`, then the grace,
    /// then the framework's `stop()`. Sends `poweroff` once. Says whether the guest
    /// powered off by itself or the framework stopped it.
    func powerOff() async -> BuildVMStop
    /// Stops the VM after a failure or a cancel: `poweroff`, 10 seconds, then the framework's
    /// `stop()`. Returns what went wrong, if anything; a VM that is already gone is fine.
    func stop() async -> String?
    /// How long the VM has been paused for disk space so far, the pause that still lasts
    /// included. The driver's answer deadlines stop while the VM is paused.
    func pausedTime() async -> Duration
    /// Why the VM is paused now; empty while it runs.
    func pauseReasons() async -> Set<VMPauseReason>
    /// Where the guest's events channel stands, so the driver can wait for a step's last
    /// output after its `stepResult`. Nil when the session cannot say; the driver then does not
    /// wait.
    func eventProgress() async -> BuildEventProgress?
    /// Closes the events connection so the host connects again and the guest sends again what
    /// the host has not acknowledged. For output a `stepResult` named that does not
    /// come.
    func reconnectEvents() async
    /// Why something outside the guest stopped the VM, such as "network gateway stopped", when it did. The driver gives it as the build's reason, since the
    /// step itself only sees a VM that went away.
    func stopFault() async -> String?
}

extension BuildVMSession {
    public func pausedTime() async -> Duration { .zero }
    public func pauseReasons() async -> Set<VMPauseReason> { [] }
    public func eventProgress() async -> BuildEventProgress? { nil }
    public func reconnectEvents() async {}
    public func stopFault() async -> String? { nil }
}

/// The state of a build VM's events channel (step output travels there, apart from
/// the control channel that carries `stepResult`).
public struct BuildEventProgress: Sendable, Equatable {
    /// True while the host holds an events connection to the guest.
    public var connected: Bool
    /// The highest event sequence number the host took. Events lost in a gap count, since they
    /// never come (`GuestChannelsStatus.lastEventSequence`).
    public var lastSequence: Int
    /// How many events connections the host has opened so far.
    public var connections: Int

    public init(connected: Bool, lastSequence: Int, connections: Int = 0) {
        self.connected = connected
        self.lastSequence = lastSequence
        self.connections = connections
    }
}

/// What starts build VMs. `VMManagerBuildHost` in the daemon; a fake in tests.
public protocol BuildVMHost: Sendable {
    func startBuildVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any BuildVMSession
    /// Whether a build VM of `memorySize` bytes would get its memory now, and how much is free.
    /// Read only.
    func memoryCheck(_ memorySize: UInt64) async -> MemoryCheck
}

extension BuildVMHost {
    /// A host with no memory budget of its own: everything fits.
    public func memoryCheck(_ memorySize: UInt64) async -> MemoryCheck {
        MemoryCheck(bytes: memorySize, freeBytes: .max, fits: true)
    }
}

/// How a build VM's start treats the memory budget.
public enum BuildMemoryRule: Sendable, Equatable {
    /// Waits in the budget's queue for as long as it takes, first in, first out.
    case wait
    /// A person's base build: refused at once when the build VM does not fit beside the VMs
    /// that run. It never waits in the budget's queue, so it never holds back a run's start.
    case refuse
    /// A base build a run start began: waits outside the budget's queue until the build VM
    /// fits, at most `limit`, then fails with a plain sentence.
    case waitUpTo(Duration)

    /// The wait of a base build that a run start began.
    // 10 minutes. A run that ends frees its memory; a longer wait leaves the
    // starting run Queued with no sign of life.
    public static let runStartWait: Duration = .seconds(600)

    /// The rule for a base build of `trigger`: a person's build (`manual`) is refused when it
    /// does not fit; any other was begun by a run start and may wait.
    public static func forBaseBuild(_ trigger: BuildTrigger) -> BuildMemoryRule {
        trigger == .manual ? .refuse : .waitUpTo(runStartWait)
    }

    /// The sentence of a refused build.
    public static func refusal(_ check: MemoryCheck) -> String {
        "Not enough free memory to build beside the active runs: the build VM needs "
            + "\(MemoryCheck.describe(check.bytes)) and \(MemoryCheck.describe(check.freeBytes)) "
            + "is free. Stop a run or try again later."
    }

    /// The sentence of a build whose wait for memory passed its limit.
    public static func waitedTooLong(_ check: MemoryCheck, limit: Duration) -> String {
        let seconds = Int(limit.components.seconds)
        let (count, unit) = seconds < 60 ? (seconds, "second") : (seconds / 60, "minute")
        let waited = "\(count) \(unit)" + (count == 1 ? "" : "s")
        return "The build waited \(waited) for free memory beside the active runs and stopped: "
            + "the build VM needs \(MemoryCheck.describe(check.bytes)) and "
            + "\(MemoryCheck.describe(check.freeBytes)) is free. Stop a run or try again later."
    }
}

/// The real host: the VM manager. The poweroff grace runs on the manager's clock.
public struct VMManagerBuildHost: BuildVMHost {
    public let manager: VMManager

    public init(manager: VMManager) {
        self.manager = manager
    }

    public func startBuildVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any BuildVMSession
    {
        let vm = try await manager.start(request, sinks: sinks)
        return ManagedBuildVM(manager: manager, vm: vm)
    }

    public func memoryCheck(_ memorySize: UInt64) async -> MemoryCheck {
        await manager.memoryCheck(memorySize)
    }
}

/// A build VM of the VM manager.
final class ManagedBuildVM: BuildVMSession {
    let manager: VMManager
    let vm: StartedVM

    init(manager: VMManager, vm: StartedVM) {
        self.manager = manager
        self.vm = vm
    }

    var vmID: VMID { vm.id }
    var disk: URL { vm.disk }
    var inbound: AsyncStream<GuestControlMessage> { vm.channels.inbound }

    func waitForHello() async throws(AviaryError) -> GuestHello {
        try await vm.channels.waitForHello()
    }

    func send(_ message: HostControlMessage) async throws(AviaryError) {
        try await vm.channels.send(message)
    }

    /// The VM manager is the one party that sends `poweroff`: its `stop` asks the guest, waits
    /// the 10 seconds and only then calls the framework's `stop()`. Its
    /// answer says which of the two ended the VM.
    func powerOff() async -> BuildVMStop {
        let reason: VMStopReason
        do {
            reason = try await manager.stop(vm.id)
        } catch {
            // The VM is gone already (it stopped before it was asked, so nobody knows whether
            // its disk is complete) or the framework's stop failed. Either way the power-off
            // was not the clean one.
            return .forced
        }
        return Self.outcome(of: reason)
    }

    /// How a build reads the reason a VM stopped.
    static func outcome(of reason: VMStopReason) -> BuildVMStop {
        switch reason {
        case .poweredOff:
            return .clean
        case .guestStopped, .forced, .error:
            // Spec is silent on a guest that stopped before it was asked. Nothing says its
            // disk is complete, so it counts as forced, as a VM already gone does above.
            return .forced
        }
    }

    func stop() async -> String? {
        do {
            try await manager.stop(vm.id)
            return nil
        } catch  where error.code == .notFound {
            return nil
        } catch {
            return error.message
        }
    }

    func pausedTime() async -> Duration {
        await manager.pausedTime(vm.id)
    }

    func pauseReasons() async -> Set<VMPauseReason> {
        await manager.pauseReasons(of: vm.id)
    }

    func eventProgress() async -> BuildEventProgress? {
        let status = await vm.channels.status()
        return BuildEventProgress(
            connected: status.connected.contains(.events), lastSequence: status.lastEventSequence,
            connections: status.eventsConnections)
    }

    func reconnectEvents() async {
        await vm.channels.reconnectEvents()
    }

    func stopFault() async -> String? {
        vm.fault
    }
}

/// The memory and processors of a build VM. Builds use the Small profile.
public struct BuildVMProfile: Sendable, Equatable {
    public var name: String
    public var cpus: Int
    public var memoryBytes: UInt64

    public init(name: String, cpus: Int, memoryBytes: UInt64) {
        self.name = name
        self.cpus = cpus
        self.memoryBytes = memoryBytes
    }

    /// The built-in Small profile: 2 processors, 4 GB. Its values do not depend on
    /// the Mac's memory (only Standard does).
    public static let small: BuildVMProfile = {
        let profile =
            BuiltInDefaults.vmProfiles(physicalMemory: 16 << 30).first { $0.name == "small" }
            ?? BuiltInVMProfile(name: "small", cpus: 2, memoryGB: 4)
        return BuildVMProfile(
            name: profile.name, cpus: profile.cpus, memoryBytes: UInt64(profile.memoryGB) << 30)
    }()

    /// The `vms.profile` column of the build VM.
    var record: RecordJSON {
        .object([
            "name": .string(name), "cpus": .int(Int64(cpus)),
            "memoryBytes": .int(Int64(clamping: memoryBytes)),
        ])
    }
}

// MARK: Jobs and reports

/// One build for the driver: what to clone, what to run, and where the version goes.
public struct BuildJob: Sendable {
    public var buildId: BuildID
    /// The line the new version joins.
    public var line: ImageLine
    public var trigger: BuildTrigger
    public var imageKey: String
    /// The id the new version gets: `img_` for a Golden Image, `base_` for a base image.
    public var imageId: AnyImageID
    /// The VM's role: `goldenBuild` or `baseBuild`.
    public var role: LinuxVMRole
    /// The image the build VM boots from, for the `vms` row.
    public var vmImageId: AnyImageID
    /// The RAW disk the build clones.
    public var sourceDisk: URL
    /// Grow the clone to this size: `image.disk`.
    public var diskBytes: UInt64?
    /// The cloud-init seed. Base builds only.
    public var seedDisk: URL?
    /// Every step, in order, with the agent's verify command last.
    public var steps: [ProvisionStepPlan]
    /// Sends `configureBuild` first, with the build's CA from its gateway and no environment.
    public var sendsConfigureBuild: Bool
    /// What the build VM's gateway enforces: the base hosts, plus the hosts of
    /// `image.build.network.allow` for a Golden Image.
    public var network: BuildNetworkPolicy
    /// The project's absolute path for `cleanImage`; empty for a base build.
    public var cleanPath: String
    /// The base image of a Golden Image; nil for a base image.
    public var base: ImageManifest.BaseReference?
    public var configSchema: Int?
    public var configHash: String?
    /// `GuestBinary.version` of the guest the image carries.
    public var guestVersion: String
    public var agentVersion: String
    /// `BaseImageBuilder.recipeDigest` of a base image; nil for a Golden Image.
    public var recipeDigest: String?
    /// `advanced.keepVM`.
    public var keepVM: Bool
    /// `images.keepVersions`, for retention after a Golden Image build.
    public var keepVersions: Int
    public var profile: BuildVMProfile
    /// When a Ready version with the same key exists by the time the build's
    /// turn comes, it becomes current and nothing is built.
    public var skipIfKeyExists: Bool
    /// How the build VM's start treats the memory budget. Golden Image builds wait in its
    /// queue; a base build follows who began it (`BuildMemoryRule.forBaseBuild`).
    public var memory: BuildMemoryRule

    public init(
        buildId: BuildID, line: ImageLine, trigger: BuildTrigger, imageKey: String,
        imageId: AnyImageID, role: LinuxVMRole, vmImageId: AnyImageID, sourceDisk: URL,
        diskBytes: UInt64?, seedDisk: URL? = nil, steps: [ProvisionStepPlan],
        sendsConfigureBuild: Bool = true, cleanPath: String,
        base: ImageManifest.BaseReference?, configSchema: Int?, configHash: String?,
        guestVersion: String, agentVersion: String, keepVM: Bool,
        keepVersions: Int = ImageSettings.defaultKeepVersions,
        profile: BuildVMProfile = .small, skipIfKeyExists: Bool = true,
        network: BuildNetworkPolicy = .base, memory: BuildMemoryRule = .wait
    ) {
        self.memory = memory
        self.network = network
        self.buildId = buildId
        self.line = line
        self.trigger = trigger
        self.imageKey = imageKey
        self.imageId = imageId
        self.role = role
        self.vmImageId = vmImageId
        self.sourceDisk = sourceDisk
        self.diskBytes = diskBytes
        self.seedDisk = seedDisk
        self.steps = steps
        self.sendsConfigureBuild = sendsConfigureBuild
        self.cleanPath = cleanPath
        self.base = base
        self.configSchema = configSchema
        self.configHash = configHash
        self.guestVersion = guestVersion
        self.agentVersion = agentVersion
        self.keepVM = keepVM
        self.keepVersions = keepVersions
        self.profile = profile
        self.skipIfKeyExists = skipIfKeyExists
    }

    /// The name of the step that runs the agent's own verify command.
    // Spec is silent on the step's name; it is shown in the log and stored as `failedStep`.
    public static let agentVerifyStepName = "agent.verify"

    /// The step that runs `agent`'s verify command, numbered `index`.
    // Spec is silent on its timeout; it gets the step default of 30 minutes.
    public static func agentVerifyStep(_ agent: AgentDefinition, index: Int) -> ProvisionStepPlan {
        ProvisionStepPlan(
            index: index, name: agentVerifyStepName, script: agent.install.verify,
            timeoutSeconds: StepFormat.defaultTimeoutSeconds, source: .verify)
    }

    /// The names of the three install steps of a base build.
    // Spec is silent on the names; they are shown in the log and stored as `failedStep`.
    public static let nodeInstallStepName = "base.node"
    public static let browserInstallStepName = "base.browser"
    public static let agentInstallStepName = "agent.install"

    /// The seed's script that installs Node.js (`imagebuilder/internal/seed`,
    /// `NodeInstallScript`).
    public static let nodeInstallScript = "/usr/local/libexec/aviary-install-node"

    /// The seed's script that installs the agent browser (`imagebuilder/internal/seed`,
    /// `BrowserInstallScript`).
    public static let browserInstallScript = "/usr/local/libexec/aviary-install-browser"

    /// The steps of a base build after the guest's hello: Node.js, the browser, the agent, then
    /// the agent's verify command. The three installs download over HTTPS through the build gateway, so they
    /// run here, after `configureBuild` gave the guest the gateway's CA, and not in cloud-init. Throws when the agent's version is not pinned.
    public static func baseBuildSteps(_ agent: AgentDefinition) throws -> [ProvisionStepPlan] {
        [
            ProvisionStepPlan(
                index: 1, name: nodeInstallStepName, script: nodeInstallScript,
                timeoutSeconds: StepFormat.defaultTimeoutSeconds, source: .step),
            ProvisionStepPlan(
                index: 2, name: browserInstallStepName, script: browserInstallScript,
                timeoutSeconds: StepFormat.defaultTimeoutSeconds, source: .step),
            ProvisionStepPlan(
                index: 3, name: agentInstallStepName, script: try agent.install.resolvedScript(),
                timeoutSeconds: StepFormat.defaultTimeoutSeconds, source: .step),
            agentVerifyStep(agent, index: 4),
        ]
    }

    /// Throws `internal` for a job whose parts do not fit together.
    func validate() throws(AviaryError) {
        func fail(_ problem: String) -> AviaryError {
            AviaryError(.internal, message: "The build job \(buildId.rawValue) \(problem).")
        }
        guard role.isBuild else { throw fail("does not use a build VM") }
        switch (line.kind, imageId, role) {
        case (.project, .golden, .goldenBuild), (.base, .base, .baseBuild):
            break
        default:
            throw fail("mixes a Golden Image and a base image")
        }
        guard seedDisk == nil || role == .baseBuild else {
            throw fail("gives a seed to a Golden Image build")
        }
        guard ContentHash.isSHA256Hex(imageKey) else { throw fail("has no image key") }
        var seen = Set<Int>()
        for step in steps {
            guard seen.insert(step.index).inserted else { throw fail("numbers two steps alike") }
        }
    }
}

/// How one build ended.
public struct BuildReport: Sendable, Equatable {
    public enum Outcome: String, Sendable, Equatable {
        /// A new version was built and is current.
        case built
        /// A Ready version with the same key existed and became current.
        case reused
        case failed
        case cancelled
    }

    public var buildId: BuildID
    public var outcome: Outcome
    /// The version that is current now: the new one, or the reused one.
    public var image: Image?
    public var failedStep: String?
    /// Why the build failed or was cancelled.
    public var message: String?
    /// The blob of the build log.
    public var logBlob: String?

    public init(
        buildId: BuildID, outcome: Outcome, image: Image? = nil, failedStep: String? = nil,
        message: String? = nil, logBlob: String? = nil
    ) {
        self.buildId = buildId
        self.outcome = outcome
        self.image = image
        self.failedStep = failedStep
        self.message = message
        self.logBlob = logBlob
    }
}

/// Why a build stopped before its seal.
struct BuildStop: Error {
    var step: String
    var message: String
    var cancelled: Bool

    static func cancelled(at step: String) -> BuildStop {
        BuildStop(step: step, message: "The build was cancelled.", cancelled: true)
    }
}

// MARK: Driver

/// Runs builds one at a time through the queue.
public final class BuildDriver: Sendable {
    /// How much longer than a step's timeout the host waits for its `stepResult` before it
    /// fails the step itself.
    // The guest ends the step at its timeout and answers at once; 60 seconds
    // covers a slow Mac without leaving a dead control channel waiting for ever.
    public static let stepAnswerGrace: Duration = .seconds(60)
    /// Spec is silent on a time limit for `configureBuild`, `collectManifest` and `cleanImage`;
    /// each gets the step default of 30 minutes.
    public static let messageAnswerTimeout: Duration = .seconds(StepFormat.defaultTimeoutSeconds)
    /// With `advanced.keepVM` a failed build's folder is kept 24 hours.
    public static let keepBuildFolderMicroseconds = VMManager.keepVMMicroseconds
    /// The reason of a build cut by a daemon death.
    // `image_builds` has no reason column, so the reason of a build that did not
    // fail in a step of its own goes to `failedStep`, and to the end of the log.
    public static let interruptedReason = "interrupted: aviaryd stopped"
    /// `failedStep` of a build refused at its turn for lack of space.
    public static let freeSpaceStep = "free space"
    /// An empty file in the build folder of a build with `advanced.keepVM`. `image_builds` has
    /// no column for the setting, so the restart reads it here and keeps the folder 24 hours.
    public static let keepVMMarkerName = VMManager.keepVMMarkerName
    /// After a `stepResult`, the driver waits for the events up to the one it names
    /// (`StepResult.lastEventSequence`), since step output and `stepResult` travel on two
    /// channels. When no new event comes for this long, it
    /// connects the events channel again; when again none comes for this long, it writes that
    /// the output was lost and ends the step.
    // 5 seconds. The wait never fails a step.
    public static let defaultStepOutputWait: Duration = .seconds(5)
    /// How often the driver looks at the events channel during that wait.
    // 20 ms.
    static let stepOutputPoll: Duration = .milliseconds(20)

    public let folder: DataFolder
    public let database: AviaryDatabase
    public let host: any BuildVMHost
    public let queue: BuildQueue
    public let store: ImageStore
    let blobs: BlobStore
    let freeBytes: @Sendable () throws(AviaryError) -> UInt64
    let clock: any TelemetryClock
    let wallClock: @Sendable () -> EpochMicroseconds
    let notes: @Sendable (String) -> Void
    /// See `defaultStepOutputWait`.
    let stepOutputWait: Duration
    /// The network gateways of build VMs: the plan before boot, the CA after it.
    let gateways: any BuildGateways
    /// Why the log is failed, for a build that is paused for it; nil while it is not.
    let logFailure: @Sendable () -> String?
    /// The images that submitted builds still clone, with how many builds clone each: from
    /// `submit` until the build ends. Base retention keeps them ("any version in
    /// use"). A build queued or running lives only in this process, so memory is
    /// enough.
    private let sources = Mutex<[String: Int]>([:])

    /// - Parameters:
    ///   - folder: the data folder.
    ///   - database: the database of the same folder.
    ///   - host: starts build VMs; `VMManagerBuildHost` in the daemon.
    ///   - queue: the build queue; one slot in v1.
    ///   - freeBytes: the free space of the data folder's volume.
    ///   - clock: for the step timeouts; stands still during sleep.
    ///   - wallClock: the times written to the database and the log.
    ///   - notes: what cannot go to a build log, such as a failed retention delete.
    ///   - stepOutputWait: see `defaultStepOutputWait`; on the clock that stands still during
    ///     sleep.
    ///   - gateways: the build VMs' gateways; `LiveBuildGateways` in the daemon. With
    ///     `NoBuildGateways` a build VM gets the attacher's default plan and no CA.
    public init(
        folder: DataFolder, database: AviaryDatabase, host: any BuildVMHost,
        queue: BuildQueue = BuildQueue(),
        freeBytes: (@Sendable () throws(AviaryError) -> UInt64)? = nil,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        wallClock: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        notes: @escaping @Sendable (String) -> Void = { _ in },
        stepOutputWait: Duration = BuildDriver.defaultStepOutputWait,
        gateways: any BuildGateways = NoBuildGateways(),
        logFailure: @escaping @Sendable () -> String? = { nil }
    ) {
        self.logFailure = logFailure
        self.gateways = gateways
        self.folder = folder
        self.database = database
        self.host = host
        self.queue = queue
        self.store = ImageStore(folder: folder)
        self.blobs = BlobStore(folder: folder)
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
        self.notes = notes
        self.stepOutputWait = stepOutputWait
    }

    /// Refuses a build when the volume has less than 13 GB free.
    public func checkFreeSpace() throws(AviaryError) {
        try FreeSpace.checkBuild(freeBytes: try freeBytes())
    }

    // MARK: Submit

    /// Records the build as queued, waits for its turn and runs it. Returns how it ended; throws
    /// only when nothing could be recorded. Cancelling the task cancels the build: one waiting
    /// in the queue ends as cancelled, one running stops at its current step.
    ///
    /// A row already recorded as queued for the same build and line, by `recordQueued`, is
    /// taken over: a base build records itself before its preparation.
    public func submit(_ job: BuildJob) async throws(AviaryError) -> BuildReport {
        try job.validate()
        let row = ImageBuild(
            id: job.buildId.rawValue, kind: job.line.kind, projectId: job.line.projectId,
            agentId: job.line.agentId, baseDefinition: job.line.baseDefinition,
            trigger: job.trigger, state: .queued, imageKey: job.imageKey)
        let source = job.vmImageId.rawValue
        sources.withLock { $0[source, default: 0] += 1 }
        defer {
            sources.withLock { sources in
                let left = (sources[source] ?? 1) - 1
                sources[source] = left > 0 ? left : nil
            }
        }
        // Shielded from a cancel: a cancelled build still gets its row, which then ends as
        // cancelled below.
        try await shieldedWrite("record the build") { db in
            if let existing = try db.imageBuild(id: row.id) {
                guard existing.state == .queued, existing.startedAt == nil,
                    existing.kind == row.kind, existing.projectId == row.projectId,
                    existing.agentId == row.agentId,
                    existing.baseDefinition == row.baseDefinition
                else {
                    throw AviaryError(
                        .conflict, message: "The build \(row.id) is recorded already.")
                }
                var taken = existing
                taken.trigger = row.trigger
                taken.imageKey = row.imageKey
                try taken.update(db)
            } else {
                try row.insert(db)
            }
        }
        guard await queue.acquire() else {
            return await detached {
                await self.endWithoutVM(
                    job, state: .cancelled, step: nil,
                    message: "The build was cancelled while it waited in the queue.")
            }
        }
        let report = await turn(job)
        await queue.release()
        return report
    }

    /// Records build `id` of `line` as queued before its job exists, so the build has a row for
    /// its whole life. `submit` takes the row over. Shielded from a cancel.
    func recordQueued(_ id: BuildID, line: ImageLine, trigger: BuildTrigger)
        async throws(AviaryError)
    {
        let row = ImageBuild(
            id: id.rawValue, kind: line.kind, projectId: line.projectId, agentId: line.agentId,
            baseDefinition: line.baseDefinition, trigger: trigger, state: .queued)
        try await shieldedWrite("record the build") { db in try row.insert(db) }
    }

    /// True while a submitted build that has not ended clones image `id`.
    func isSourceInUse(_ id: String) -> Bool {
        sources.withLock { $0[id] != nil }
    }

    /// The build's turn in the queue.
    private func turn(_ job: BuildJob) async -> BuildReport {
        if Task.isCancelled {
            return await detached {
                await self.endWithoutVM(
                    job, state: .cancelled, step: nil,
                    message: "The build was cancelled before it started.")
            }
        }
        if job.skipIfKeyExists {
            do {
                if let reused = try await reuseReadyVersion(job) { return reused }
            } catch {
                // The database refuses a write from a cancelled task, so a cancel here is a
                // cancel, not a failure.
                let cancelled = Task.isCancelled
                return await detached {
                    await self.endWithoutVM(
                        job, state: cancelled ? .cancelled : .failed,
                        step: cancelled ? nil : "resolve",
                        message: cancelled
                            ? "The build was cancelled before it started." : error.message)
                }
            }
        }
        do {
            try checkFreeSpace()
        } catch {
            return await detached {
                await self.endWithoutVM(
                    job, state: .failed, step: Self.freeSpaceStep, message: error.message)
            }
        }
        return await run(job)
    }

    /// At the build's turn: a Ready version with the key becomes current.
    private func reuseReadyVersion(_ job: BuildJob) async throws(AviaryError) -> BuildReport? {
        let now = wallClock()
        let line = job.line
        let key = job.imageKey
        let id = job.buildId.rawValue
        let message = "A ready version with the same image key exists, so nothing is built."
        let log = BuildLog.appending(message, to: Data(), time: now)
        let blobs = self.blobs
        let store = self.store
        let found: Image? = try await write("reuse the ready version") { db in
            guard let ready = try store.reuseVersion(db, withKey: key, in: line) else {
                return nil
            }
            let hash = try blobs.put(log)
            try Self.endBuild(
                db, id: id, state: .succeeded, endedAt: now, failedStep: nil, logBlob: hash,
                imageId: ready.id, startedAt: now)
            return ready
        }
        guard let found else { return nil }
        return BuildReport(
            buildId: job.buildId, outcome: .reused, image: found, message: message,
            logBlob: ContentHash.sha256Hex(log))
    }

    // MARK: Run

    /// Steps 3 to 10.
    private func run(_ job: BuildJob) async -> BuildReport {
        let startedAt = wallClock()
        let buildFolder = folder.buildFolder(job.buildId)
        let log: BuildLog
        do {
            try Self.makeBuildFolder(buildFolder)
            if job.keepVM { try VMManager.writeKeepMarker(in: buildFolder) }
            log = try BuildLog(folder: buildFolder, now: wallClock)
            let id = job.buildId.rawValue
            try await write("mark the build running") { db in
                try db.execute(
                    sql: "UPDATE image_builds SET state = 'running', startedAt = ? WHERE id = ?",
                    arguments: [startedAt, id])
            }
        } catch {
            try? DiskOps.deleteFolder(at: buildFolder)
            // The database refuses a write from a cancelled task: a cancel here ends the build
            // as cancelled, not as failed (the two are kept apart).
            let cancelled = Task.isCancelled
            return await detached {
                await self.endWithoutVM(
                    job, state: cancelled ? .cancelled : .failed, step: "start",
                    message: cancelled ? "The build was cancelled." : error.message)
            }
        }
        log.note(
            "Build \(job.buildId.rawValue) of \(Self.describe(job.line)) started (trigger "
                + "\(job.trigger.rawValue), image key \(job.imageKey)).")

        var session: (any BuildVMSession)?
        var registered = false
        let answers = GuestAnswers(clock: clock)
        let report: BuildReport
        do throws(BuildStop) {
            try registerNetwork(job, log: log)
            registered = true
            session = try await startVM(job, answers: answers, log: log)
            let guest = try await converse(job, session: session!, answers: answers, log: log)
            if Task.isCancelled { throw BuildStop.cancelled(at: "seal") }
            let ended = session
            report = await detached {
                await self.seal(
                    job, log: log, buildFolder: buildFolder, startedAt: startedAt,
                    guest: guest, session: ended)
            }
        } catch {
            let failed = session
            report = await detached {
                await self.fail(
                    job, stop: error, log: log, buildFolder: buildFolder, session: failed,
                    storedLog: nil)
            }
        }
        // The VM has powered off or been stopped by now, on every path: the plan goes. A plan
        // this build could not register belongs to no one it may remove.
        if registered {
            let gateways = self.gateways
            let id = job.buildId
            await Task { await gateways.release(build: id) }.value
        }
        return report
    }

    /// Registers what the build VM's gateway enforces, before the VM boots.
    private func registerNetwork(_ job: BuildJob, log: BuildLog) throws(BuildStop) {
        do {
            try gateways.register(job.network, build: job.buildId)
        } catch {
            throw BuildStop(step: "network", message: error.message, cancelled: false)
        }
        log.note(
            "The build VM's network gateway allows only these hosts: "
                + job.network.hosts.joined(separator: ", ") + ". No credential.")
    }

    private func startVM(
        _ job: BuildJob, answers: GuestAnswers, log: BuildLog
    ) async throws(BuildStop) -> any BuildVMSession {
        let request = VMStartRequest(
            role: job.role, imageId: job.vmImageId, sourceDisk: job.sourceDisk,
            buildId: job.buildId, diskSize: job.diskBytes, seedDisk: job.seedDisk,
            // A build VM never gets the Rosetta share.
            rosetta: false, cpuCount: job.profile.cpus, memorySize: job.profile.memoryBytes,
            keepVM: job.keepVM, profile: job.profile.record)
        let sinks = VMSinks(
            console: { line in log.console(line) },
            guest: GuestChannelHandlers(
                record: { record in
                    // A paused guest is silent for the reason the pause already gave.
                    if case .noResponse = record, answers.isPaused { return }
                    if let text = Self.describe(record) { log.note(text) }
                },
                stepOutput: { output in log.stepOutput(output) },
                eventGap: { gap in
                    log.note(
                        "Step output events \(gap.lowerBound) to \(gap.upperBound) were lost.")
                },
                notice: { notice in
                    log.note(notice.message)
                    // An answer that never arrived may be the one the driver waits for, so the
                    // step it belongs to cannot be judged.
                    if case .answersLost(let lost) = notice { answers.lose(lost) }
                }))
        log.note(
            "Starting the \(job.role.displayName): \(job.profile.name) profile, "
                + "\(job.profile.cpus) processors, \(job.profile.memoryBytes >> 30) GB, "
                + "no shared folder.")
        if job.memory == .wait {
            do {
                let session = try await host.startBuildVM(request, sinks: sinks)
                log.note("The build VM \(session.vmID.rawValue) started.")
                return session
            } catch {
                if Task.isCancelled { throw .cancelled(at: "start VM") }
                throw BuildStop(step: "start VM", message: error.message, cancelled: false)
            }
        }
        return try await startWithinMemory(job, request: request, sinks: sinks, log: log)
    }

    /// A start under `refuse` or `waitUpTo`: the build VM starts only when it fits now, and a
    /// start that the budget would still queue (another VM took the memory in between) is
    /// cancelled, so the build never waits in front of a run's start.
    private func startWithinMemory(
        _ job: BuildJob, request: VMStartRequest, sinks: VMSinks, log: BuildLog
    ) async throws(BuildStop) -> any BuildVMSession {
        let bytes = job.profile.memoryBytes
        let clock = ContinuousClock()
        let started = clock.now
        var noted = false
        while true {
            let check = await host.memoryCheck(bytes)
            if Task.isCancelled { throw .cancelled(at: "start VM") }
            if check.fits {
                switch await startUnqueued(request, sinks: sinks) {
                case .started(let session):
                    log.note("The build VM \(session.vmID.rawValue) started.")
                    return session
                case .failed(let error):
                    if Task.isCancelled { throw .cancelled(at: "start VM") }
                    throw BuildStop(step: "start VM", message: error.message, cancelled: false)
                case .wouldWait:
                    if Task.isCancelled { throw .cancelled(at: "start VM") }
                }
            }
            switch job.memory {
            case .wait, .refuse:
                let now = await host.memoryCheck(bytes)
                throw BuildStop(
                    step: "start VM",
                    message: BuildMemoryRule.refusal(check.fits ? now : check), cancelled: false)
            case .waitUpTo(let limit):
                if clock.now - started >= limit {
                    throw BuildStop(
                        step: "start VM",
                        message: BuildMemoryRule.waitedTooLong(check, limit: limit),
                        cancelled: false)
                }
                if !noted {
                    noted = true
                    log.note(
                        "Waiting for free memory beside the active runs: the build VM needs "
                            + "\(MemoryCheck.describe(check.bytes)) and "
                            + "\(MemoryCheck.describe(check.freeBytes)) is free.")
                }
                let pause = min(Self.memoryPoll, limit / 10)
                do {
                    try await Task.sleep(for: pause)
                } catch {
                    throw .cancelled(at: "start VM")
                }
            }
        }
    }

    /// How often a build that waits for memory looks again.
    static let memoryPoll: Duration = .seconds(1)

    private enum UnqueuedStart {
        case started(any BuildVMSession)
        case failed(AviaryError)
        /// The budget would have queued the start; it was cancelled before it took memory.
        case wouldWait
    }

    /// Starts the build VM and cancels the start when the budget makes it wait.
    private func startUnqueued(_ request: VMStartRequest, sinks: VMSinks) async -> UnqueuedStart {
        let gate = StartGate()
        var sinks = sinks
        sinks.waitingForMemory = { _, _ in gate.queued() }
        let host = host
        let task = Task { () -> Result<any BuildVMSession, AviaryError> in
            do throws(AviaryError) {
                return .success(try await host.startBuildVM(request, sinks: sinks))
            } catch {
                return .failure(error)
            }
        }
        gate.set(task)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        switch result {
        case .success(let session):
            return .started(session)
        case .failure(let error):
            return gate.wasQueued ? .wouldWait : .failed(error)
        }
    }

    /// Cancels a start once the budget says it has to wait.
    private final class StartGate: Sendable {
        typealias Start = Task<Result<any BuildVMSession, AviaryError>, Never>
        private let state = Mutex<(task: Start?, queued: Bool)>((nil, false))

        func set(_ task: Start) {
            let cancel = state.withLock { state -> Bool in
                state.task = task
                return state.queued
            }
            if cancel { task.cancel() }
        }

        func queued() {
            let task = state.withLock { state -> Start? in
                state.queued = true
                return state.task
            }
            task?.cancel()
        }

        var wasQueued: Bool { state.withLock { $0.queued } }
    }

    /// What the guest reported, for the manifest.
    struct GuestResult: Sendable {
        var hello: GuestHello
        var manifest: GuestManifest
    }

    /// Steps 5 to 8: hello, `configureBuild`, the steps, verify, `collectManifest`,
    /// `cleanImage`, `poweroff`.
    private func converse(
        _ job: BuildJob, session: any BuildVMSession, answers: GuestAnswers, log: BuildLog
    ) async throws(BuildStop) -> GuestResult {
        let pump = Task {
            for await message in session.inbound { answers.put(message) }
            answers.finish()
        }
        defer { pump.cancel() }
        let logFailure = logFailure
        let pauses = Task { await Self.reportPauses(session, answers, log, logFailure) }
        defer { pauses.cancel() }

        log.note("Waiting for the guest's hello. No time limit applies.")
        let hello: GuestHello
        do {
            hello = try await session.waitForHello()
        } catch {
            if Task.isCancelled { throw .cancelled(at: "hello") }
            throw BuildStop(step: "hello", message: error.message, cancelled: false)
        }
        log.note(
            "The guest said hello: aviary-guest \(hello.guestVersion), \(hello.os), "
                + "protocol \(hello.protocolNumber).")

        if job.sendsConfigureBuild {
            // The build's own CA from its gateway, and no credential: build VMs never
            // receive credentials. The guest's clean step removes the CA.
            let certificate: String?
            do {
                certificate = try gateways.caCertificate(build: job.buildId)
            } catch {
                throw BuildStop(step: "configureBuild", message: error.message, cancelled: false)
            }
            let configure = ConfigureBuild(
                buildId: job.buildId.rawValue, caCertificate: certificate ?? "", environment: [:])
            try await send(.configureBuild(configure), step: "configureBuild", session, log)
            try await answer(
                answers, step: "configureBuild", timeout: Self.messageAnswerTimeout, session, log
            ) { (message: GuestControlMessage) -> Match<Void> in
                switch message {
                case .ready:
                    return .done(())
                case .status(let status) where status.state == "configureFailed":
                    return .failed("The guest could not take the build's configuration.")
                default:
                    return .ignore
                }
            }
            log.note("The guest took the build's configuration.")
        }

        for step in job.steps {
            if Task.isCancelled { throw .cancelled(at: step.name) }
            try await runStep(step, answers: answers, session: session, log: log)
        }
        // "the guest agent answers": it answered every step above, the
        // agent's verify command last. Spec is silent on a separate check. Declared users
        // (image.users) are not in v1.
        log.note("Every step and verify command passed, and the guest agent answers.")

        if Task.isCancelled { throw .cancelled(at: "collectManifest") }
        try await send(.collectManifest, step: "collectManifest", session, log)
        let manifest: GuestManifest = try await answer(
            answers, step: "collectManifest", timeout: Self.messageAnswerTimeout, session, log
        ) { (message: GuestControlMessage) -> Match<GuestManifest> in
            switch message {
            case .manifest(let manifest):
                return .done(manifest)
            case .status(let status) where status.state == "manifestFailed":
                return .failed("The guest could not collect the manifest.")
            default:
                return .ignore
            }
        }
        log.note(
            "Manifest: \(manifest.packages.count) packages, \(manifest.setuidFiles.count) "
                + "setuid or setgid files.")

        if Task.isCancelled { throw .cancelled(at: "cleanImage") }
        try await send(
            .cleanImage(CleanImage(projectPath: job.cleanPath)), step: "cleanImage", session, log)
        try await answer(
            answers, step: "cleanImage", timeout: Self.messageAnswerTimeout, session, log
        ) { (message: GuestControlMessage) -> Match<Void> in
            switch message {
            case .status(let status) where status.state == "cleaned":
                return .done(())
            case .status(let status) where status.state == "cleanFailed":
                return .failed(
                    "The guest could not clean the image, or a path under the project's folder "
                        + "exists in it. The console lines above say which.")
            default:
                return .ignore
            }
        }
        log.note("The guest cleaned the image.")

        if Task.isCancelled { throw .cancelled(at: "poweroff") }
        log.note("Powering the build VM off.")
        switch await session.powerOff() {
        case .clean:
            log.note("The build VM powered off.")
        case .forced:
            throw BuildStop(
                step: "poweroff",
                message: "The build VM did not power off by itself and was stopped, so its "
                    + "disk may be incomplete.",
                cancelled: false)
        }
        return GuestResult(hello: hello, manifest: manifest)
    }

    private func runStep(
        _ step: ProvisionStepPlan, answers: GuestAnswers, session: any BuildVMSession,
        log: BuildLog
    ) async throws(BuildStop) {
        let (timeoutMs, overflow) = step.timeoutSeconds.multipliedReportingOverflow(by: 1000)
        guard !overflow, step.timeoutSeconds > 0 else {
            throw BuildStop(
                step: step.name, message: "The step's timeout is out of range.", cancelled: false)
        }
        log.note(
            "Step \(step.index) \"\(step.name)\" started (timeout "
                + "\(Self.describeSeconds(step.timeoutSeconds))).")
        try await send(
            .provisionStep(
                ProvisionStep(
                    index: step.index, name: step.name, script: step.script,
                    timeoutMs: timeoutMs)),
            step: step.name, session, log)
        let wait = Duration.seconds(step.timeoutSeconds) + Self.stepAnswerGrace
        let result: StepResult = try await answer(
            answers, step: step.name, timeout: wait, session, log
        ) { (message: GuestControlMessage) -> Match<StepResult> in
            if case .stepResult(let result) = message, result.index == step.index {
                return .done(result)
            }
            return .ignore
        }
        await waitForStepOutput(session, result, log: log)
        log.endStep(step.index)
        guard result.exitCode == 0 else {
            throw BuildStop(
                step: step.name, message: Self.describeExit(result), cancelled: false)
        }
        log.note("Step \(step.index) \"\(step.name)\" passed in \(result.durationMs) ms.")
    }

    private func send(
        _ message: HostControlMessage, step: String, _ session: any BuildVMSession, _ log: BuildLog
    ) async throws(BuildStop) {
        // A message over a limit of the guest protocol is refused before any send, with its own
        // words: the guest was never asked, so it is not a guest that cannot be reached.
        if let refusal = Self.limitRefusal(message) {
            throw BuildStop(step: step, message: refusal, cancelled: false)
        }
        do {
            try await session.send(message)
        } catch {
            if Task.isCancelled { throw .cancelled(at: step) }
            // Spec is silent on a send that fails: the message may not have reached the guest,
            // and sending it twice could run a step twice, so the step fails.
            throw BuildStop(
                step: step, message: "The guest could not be reached: \(error.message)",
                cancelled: false)
        }
    }

    private enum Match<T> {
        case done(T)
        case failed(String)
        case ignore
    }

    /// Step output travels on the events channel and `stepResult` on the control channel, with
    /// no order between them. The `stepResult` names the sequence number of the
    /// step's last event, so before the step ends this waits until the host has the events up
    /// to it. A cancel ends the wait. It never fails the step.
    ///
    /// Events the guest dropped beyond its 8 MiB outbox never make this wait: the guest drops
    /// the oldest ones and keeps the newest, so the named event still comes, and the dropped
    /// ones before it arrive as a gap, which the build log records and which counts as received.
    ///
    /// When no new event comes for `stepOutputWait`, the events channel is connected again, so
    /// the guest sends again what the host has not acknowledged. When again none comes for that
    /// long, the build log says that the output up to the named event was lost, and the step
    /// ends. Output that comes later still is not in the stored log.
    private func waitForStepOutput(
        _ session: any BuildVMSession, _ result: StepResult, log: BuildLog
    ) async {
        let wanted = result.lastEventSequence
        guard wanted > 0, var seen = await session.eventProgress() else { return }
        let clock = SuspendingClock()
        var since = clock.now
        var reconnectedFrom: Int?
        while seen.lastSequence < wanted {
            do {
                try await clock.sleep(for: Self.stepOutputPoll)
            } catch {
                return
            }
            guard let now = await session.eventProgress() else { return }
            if now != seen {
                // A new event, or the events channel went away or came back.
                seen = now
                since = clock.now
                continue
            }
            guard clock.now - since >= stepOutputWait else { continue }
            guard let before = reconnectedFrom else {
                log.note(
                    "The output of step \(result.index) up to sequence \(wanted) has not arrived; "
                        + "the host has events up to \(seen.lastSequence). Connecting the events "
                        + "channel again.")
                reconnectedFrom = seen.connections
                await session.reconnectEvents()
                since = clock.now
                continue
            }
            let how =
                seen.connections > before
                ? "also after the events channel was connected again"
                : "and the events channel could not be connected again"
            log.note(
                "The output of step \(result.index) up to sequence \(wanted) was lost: the host "
                    + "has events only up to \(seen.lastSequence), \(how).")
            return
        }
    }

    /// Waits for the answer `match` accepts, until `timeout` has passed. The time the build VM
    /// spends paused for disk space does not count (low disk pauses a VM, it does not end it;
    /// only the step timeout end a build).
    private func answer<T>(
        _ answers: GuestAnswers, step: String, timeout: Duration,
        _ session: any BuildVMSession, _ log: BuildLog,
        _ match: (GuestControlMessage) -> Match<T>
    ) async throws(BuildStop) -> T {
        let started = clock.now()
        let pausedBefore = await session.pausedTime()
        var deadline = started + timeout
        while true {
            switch await answers.next(timeout: deadline - clock.now()) {
            case .message(let message):
                switch match(message) {
                case .done(let value):
                    return value
                case .failed(let reason):
                    throw BuildStop(step: step, message: reason, cancelled: false)
                case .ignore:
                    // An answer to something else (an answer held across a
                    // reconnect, a status nobody asked for) is logged and passed over.
                    log.note("Passed over \(Self.describe(message)) while waiting for \(step).")
                }
            case .ended:
                throw BuildStop(
                    step: step, message: "The build VM stopped before it answered.",
                    cancelled: false)
            case .answersLost(let lost):
                throw BuildStop(
                    step: step,
                    message: "The guest's \(Self.describeAnswers(lost)) never arrived, so the "
                        + "result of \(step) is not known. The guest could not keep them while "
                        + "no control connection was open.",
                    cancelled: false)
            case .timedOut:
                // While the VM is paused its pause grows with the clock, so the deadline moves
                // on with it and the wait goes on.
                let paused = await session.pausedTime() - pausedBefore
                let moved = started + timeout + max(paused, .zero)
                if moved > clock.now() {
                    deadline = moved
                    continue
                }
                throw BuildStop(
                    step: step,
                    message: "No answer came within \(Self.describe(timeout)).",
                    cancelled: false)
            case .cancelled:
                throw .cancelled(at: step)
            }
        }
    }

    // MARK: Seal and activate

    /// Steps 9 and 10, run where a cancel no longer reaches: once the VM has powered off, the
    /// build finishes or fails as a whole.
    private func seal(
        _ job: BuildJob, log: BuildLog, buildFolder: URL, startedAt: EpochMicroseconds,
        guest: GuestResult, session: (any BuildVMSession)?
    ) async -> BuildReport {
        var storedLog: String?
        var installed: URL?
        var step = "seal"
        do {
            let disk = buildFolder.appendingPathComponent(VMManager.diskFileName)
            let digest = try DiskOps.sha256Hex(of: disk)
            let line = job.line
            let version = try await read("read the next version") { db in
                try db.nextImageVersion(in: line)
            }
            let builtAt = wallClock()
            var manifest = ImageManifest(
                id: job.imageId.rawValue, version: version, digest: digest,
                imageKey: job.imageKey, base: job.base, configSchema: job.configSchema,
                configHash: job.configHash, builtAt: builtAt, buildId: job.buildId.rawValue,
                durationMs: max(0, (builtAt - startedAt) / 1000), guestVersion: job.guestVersion,
                agentVersion: job.agentVersion,
                packages: Self.packages(guest.manifest), setuid: Self.setuid(guest.manifest),
                log: String(repeating: "0", count: 64))
            manifest.recipeDigest = job.recipeDigest
            // Every field but the log is final: check them before the log is closed, so a fault
            // is still written to it.
            try manifest.validate()
            log.note(
                "Sealing version \(version) as \(job.imageId.rawValue): disk digest \(digest).")
            let hash = try log.store(in: blobs)
            storedLog = hash
            let id = job.buildId.rawValue
            try await write("record the build log") { db in
                try db.execute(
                    sql: "UPDATE image_builds SET logBlob = ? WHERE id = ?", arguments: [hash, id])
            }
            unlink(log.url.path)
            // The sealed folder holds only the disk and the manifest.
            unlink(buildFolder.appendingPathComponent(Self.keepVMMarkerName).path)
            manifest.log = hash
            try manifest.write(toFolder: buildFolder)
            let target = try store.install(buildFolder: buildFolder, as: job.imageId)
            installed = target

            step = "activate"
            let image = Image(
                id: job.imageId.rawValue, kind: line.kind, baseDefinition: line.baseDefinition,
                projectId: line.projectId, agentId: line.agentId, guest: line.guest,
                version: version, imageKey: job.imageKey, digest: digest,
                baseImageId: job.base?.id, configSchema: job.configSchema,
                configHash: job.configHash, state: .ready, current: false,
                path: ImageStore.relativePath(of: job.imageId),
                sizeBytes: ImageStore.allocatedBytes(
                    of: target.appendingPathComponent(VMManager.diskFileName)),
                builtAt: builtAt, buildId: job.buildId.rawValue,
                manifest: try Self.record(of: manifest))
            let endedAt = wallClock()
            try await write("activate the new version") { db in
                try image.insert(db)
                try db.activateImage(id: image.id)
                try Self.endBuild(
                    db, id: id, state: .succeeded, endedAt: endedAt, failedStep: nil,
                    logBlob: hash, imageId: image.id, startedAt: nil)
            }
            var current = image
            current.current = true
            if line.kind == .project { await applyRetention(job, built: current) }
            return BuildReport(
                buildId: job.buildId, outcome: .built, image: current, logBlob: hash)
        } catch {
            let message = (error as? AviaryError)?.message ?? "\(error)"
            if let installed { try? DiskOps.deleteFolder(at: installed) }
            return await fail(
                job, stop: BuildStop(step: step, message: message, cancelled: false), log: log,
                buildFolder: buildFolder, session: session, storedLog: storedLog)
        }
    }

    /// Retention after a Golden Image build: keep the current version, the previous
    /// `keepVersions - 1` and every version in use; delete the rest.
    private func applyRetention(_ job: BuildJob, built: Image) async {
        let line = job.line
        do {
            let (versions, vms) = try await read("read the versions") { db in
                (try db.images(in: line), try db.vmsLeftRunning())
            }
            let build = ImageBuild(
                id: job.buildId.rawValue, kind: line.kind, trigger: job.trigger,
                state: .succeeded, imageId: built.id)
            let plan = Retention.afterBuild(
                build, versions: versions, inUse: ImageUse.versionsInUse(vms: vms),
                keepVersions: job.keepVersions)
            for id in plan.delete {
                guard let image = versions.first(where: { $0.id == id }) else { continue }
                // A superseded version can become current again after the
                // versions above were read. Such a version is not marked, so it is kept.
                let marked = try await write("mark \(id) for deletion") { db -> Bool in
                    try Self.markGoldenForDeletion(db, id: id)
                }
                guard marked else { continue }
                try store.deleteVersionFolder(of: image)
                // Spec is silent on the row of a deleted version: it goes with its folder.
                try await write("delete the row of \(id)") { db in
                    try db.execute(sql: "DELETE FROM images WHERE id = ?", arguments: [id])
                }
            }
        } catch {
            notes("Retention after build \(job.buildId.rawValue) stopped: \(error)")
        }
    }

    /// Marks Golden Image version `id` `deleting` in the caller's transaction, unless it became
    /// current again or a VM that has not stopped uses it, either of which can happen after the
    /// versions and VMs were read. Returns whether it was marked.
    static func markGoldenForDeletion(_ db: GRDB.Database, id: String) throws -> Bool {
        let running =
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM vms WHERE state <> 'stopped' AND imageId = ?",
                arguments: [id]) ?? 0
        guard running == 0 else { return false }
        try db.execute(
            sql: """
                UPDATE images SET state = 'deleting', current = 0
                WHERE id = ? AND current = 0
                """,
            arguments: [id])
        return db.changesCount > 0
    }

    // MARK: Failure

    /// Ends a build that stopped: stops the VM, keeps the log, deletes the folder (or keeps it
    /// 24 hours with `advanced.keepVM`), records the end. Nothing else changes.
    private func fail(
        _ job: BuildJob, stop: BuildStop, log: BuildLog, buildFolder: URL,
        session: (any BuildVMSession)?, storedLog: String?
    ) async -> BuildReport {
        // The person sees the real reason. A VM stopped from outside the guest (a dead
        // network gateway) makes the step see only a VM that went away, so the fault is the
        // build's reason and the step's own words follow it in the log.
        var adjusted = stop
        var sawItself: String?
        var fault = await session?.stopFault()
        if fault == nil { fault = gateways.stoppedMessage(build: job.buildId) }
        if !stop.cancelled, let fault {
            sawItself = stop.message
            adjusted.message = fault
        }
        let stop = adjusted
        if stop.cancelled {
            log.note("The build was cancelled at step \"\(stop.step)\".")
        } else {
            log.note("The build failed at step \"\(stop.step)\": \(stop.message)")
        }
        if let sawItself {
            log.note("What step \"\(stop.step)\" saw itself: \(sawItself)")
        }
        log.note("Nothing else changed: the previous version, if any, stays current.")
        if job.keepVM {
            log.note("The build's disk is kept for 24 hours (advanced.keepVM).")
        }
        if let session, let problem = await session.stop() {
            log.note("Stopping the build VM failed: \(problem)")
        }
        var hash: String?
        do {
            hash = try log.store(in: blobs)
        } catch {
            notes("The log of build \(job.buildId.rawValue) could not be stored: \(error.message)")
        }
        if !job.keepVM {
            do {
                try DiskOps.deleteFolder(at: buildFolder)
            } catch {
                notes(
                    "The folder of build \(job.buildId.rawValue) could not be deleted: "
                        + "\(error.message)")
            }
        }
        let state: BuildState = stop.cancelled ? .cancelled : .failed
        let id = job.buildId.rawValue
        let endedAt = wallClock()
        let finalLog = hash ?? storedLog
        do {
            try await write("record the end of the build") { db in
                try Self.endBuild(
                    db, id: id, state: state, endedAt: endedAt, failedStep: stop.step,
                    logBlob: finalLog, imageId: nil, startedAt: nil)
            }
        } catch {
            notes("The end of build \(id) could not be recorded: \(error.message)")
        }
        if let storedLog, let hash, storedLog != hash {
            _ = try? await BlobRefs(database: database, store: blobs).deleteIfUnreferenced(
                storedLog)
        }
        return BuildReport(
            buildId: job.buildId, outcome: stop.cancelled ? .cancelled : .failed,
            failedStep: stop.step, message: stop.message, logBlob: hash ?? storedLog)
    }

    /// Ends a build that never started a VM, with a log of one line.
    private func endWithoutVM(
        _ job: BuildJob, state: BuildState, step: String?, message: String
    ) async -> BuildReport {
        let now = wallClock()
        let data = BuildLog.appending(message, to: Data(), time: now)
        let hash = try? blobs.put(data)
        let id = job.buildId.rawValue
        do {
            try await write("record the end of the build") { db in
                try Self.endBuild(
                    db, id: id, state: state, endedAt: now, failedStep: step, logBlob: hash,
                    imageId: nil, startedAt: nil)
            }
        } catch {
            notes("The end of build \(id) could not be recorded: \(error.message)")
        }
        return BuildReport(
            buildId: job.buildId, outcome: state == .cancelled ? .cancelled : .failed,
            failedStep: step, message: message, logBlob: hash)
    }

    static func endBuild(
        _ db: GRDB.Database, id: String, state: BuildState, endedAt: EpochMicroseconds,
        failedStep: String?, logBlob: String?, imageId: String?, startedAt: EpochMicroseconds?
    ) throws {
        guard var build = try db.imageBuild(id: id) else {
            throw AviaryError(.notFound, message: "The build \(id) is not recorded.")
        }
        build.state = state
        build.endedAt = endedAt
        build.failedStep = failedStep
        if let logBlob { build.logBlob = logBlob }
        build.imageId = imageId
        if build.startedAt == nil, let startedAt { build.startedAt = startedAt }
        try build.update(db)
    }

    // MARK: Restart

    /// At start-up, before any build: every build a dead daemon left
    /// queued or running is marked `failed` with the reason "interrupted: aviaryd stopped", its
    /// log is kept as a blob with the reason at its end, and its folder is deleted. Then version
    /// folders with no row (a crash between the move and the activation) and expired build
    /// folders are deleted. Returns the builds marked failed.
    public func recoverAfterRestart() async throws(AviaryError) -> [String] {
        let cut = try await read("read the builds") { db in
            try db.imageBuilds(in: .running) + db.imageBuilds(in: .queued)
        }
        var marked: [String] = []
        for build in cut {
            let now = wallClock()
            let buildID = BuildID(rawValue: build.id)
            var data = Data()
            if let old = build.logBlob, let stored = try? blobs.get(hash: old) {
                data = stored
            } else if let buildID {
                let live = folder.buildFolder(buildID).appendingPathComponent(BuildLog.fileName)
                data = (try? Data(contentsOf: live)) ?? Data()
            }
            data = BuildLog.appending(Self.interruptedReason, to: data, time: now)
            // An interrupted build with `advanced.keepVM` keeps its disk 24 hours.
            // The marker says so; `sweepBuildFolders` deletes the folder once the 24 hours
            // from the end recorded below are over.
            let kept = buildID.map { VMManager.hasKeepMarker(in: folder.buildFolder($0)) } ?? false
            if kept {
                data = BuildLog.appending(
                    "The build's disk is kept for 24 hours (advanced.keepVM).", to: data,
                    time: now)
            }
            let hash: String
            do {
                hash = try blobs.put(data)
            } catch {
                throw ImageStore.mapped(error, "store the log of build \(build.id)")
            }
            if let buildID, !kept {
                try DiskOps.deleteFolder(at: folder.buildFolder(buildID))
            }
            let id = build.id
            try await write("record the end of build \(id)") { db in
                try Self.endBuild(
                    db, id: id, state: .failed, endedAt: now, failedStep: Self.interruptedReason,
                    logBlob: hash, imageId: nil, startedAt: nil)
            }
            if let old = build.logBlob, old != hash {
                _ = try? await BlobRefs(database: database, store: blobs).deleteIfUnreferenced(old)
            }
            marked.append(build.id)
        }
        try await finishCutDeletes()
        try await deleteVersionFoldersWithoutRow()
        _ = try await sweepBuildFolders()
        return marked
    }

    /// Finishes the retention deletes a daemon death cut (older versions "are
    /// deleted when unused"): every version in state `deleting` that no VM uses loses its
    /// folder, then its row. A folder that cannot be deleted keeps its row for the next start.
    private func finishCutDeletes() async throws(AviaryError) {
        let cut = try await read("read the versions being deleted") { db in
            try Image.fetchAll(
                db,
                sql: """
                    SELECT * FROM images WHERE state = 'deleting' AND id NOT IN (
                        SELECT imageId FROM vms WHERE state <> 'stopped' AND imageId IS NOT NULL)
                    ORDER BY id
                    """)
        }
        for image in cut {
            do {
                try store.deleteVersionFolder(of: image)
            } catch {
                notes("The folder of \(image.id), which was being deleted, stays: \(error.message)")
                continue
            }
            let id = image.id
            try await write("delete the row of \(id)") { db in
                try db.execute(
                    sql: "DELETE FROM images WHERE id = ? AND state = 'deleting'", arguments: [id])
            }
            notes("Finished deleting \(id), which a stopped aviaryd had begun to delete.")
        }
    }

    /// Deletes the folders under `images/.building/` that no build needs any more: those of
    /// builds that ended, unless the build ended less than 24 hours ago (a folder kept with
    /// `advanced.keepVM`), and those with no build row. Returns the deleted folders' names.
    // Spec is silent on a folder whose name is not a build id: it is not Aviary's, so it stays.
    @discardableResult
    public func sweepBuildFolders() async throws(AviaryError) -> [String] {
        let now = wallClock()
        var deleted: [String] = []
        for name in try Self.children(of: folder.buildingImages) {
            guard let id = BuildID(rawValue: name) else { continue }
            let build = try await read("read build \(name)") { db in
                try db.imageBuild(id: name)
            }
            if let build {
                switch build.state {
                case .queued, .running:
                    continue
                case .succeeded, .failed, .cancelled, .interrupted:
                    if let ended = build.endedAt, now - ended < Self.keepBuildFolderMicroseconds {
                        continue
                    }
                }
            }
            try DiskOps.deleteFolder(at: folder.buildFolder(id))
            deleted.append(name)
        }
        return deleted.sorted()
    }

    /// Deletes version folders that have no `images` row: what a crash between the move into
    /// place and the activation transaction leaves.
    private func deleteVersionFoldersWithoutRow() async throws(AviaryError) {
        for parent in [folder.projectImages, folder.baseImages] {
            for name in try Self.children(of: parent) {
                guard let id = AnyImageID(rawValue: name) else { continue }
                // A custom image (golden image) has no `images` row and its folder lives in
                // `images/custom/`: never swept here. A name that does not belong in this
                // parent maps to another folder and is skipped too.
                if case .custom = id { continue }
                guard
                    store.versionFolder(id).standardizedFileURL.path
                        == parent.appendingPathComponent(name, isDirectory: true)
                        .standardizedFileURL.path
                else { continue }
                let row = try await read("read image \(name)") { db in try db.image(id: name) }
                if row == nil {
                    try DiskOps.deleteFolder(at: store.versionFolder(id))
                    notes("Deleted the folder of \(name), which no image version records.")
                }
            }
        }
    }

    // MARK: Helpers

    /// Runs `body` where the caller's cancel does not reach, for the work that must finish:
    /// recording the end of a build and cleaning up after it.
    private func detached(
        _ body: @escaping @Sendable () async -> BuildReport
    ) async -> BuildReport {
        await Task { await body() }.value
    }

    /// `write` in a task of its own, so a cancel of the caller's task cannot refuse it: the
    /// database refuses a write from a cancelled task.
    func shieldedWrite<T: Sendable>(
        _ action: String, _ body: @escaping @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        let result = await Task { () async -> Result<T, AviaryError> in
            do throws(AviaryError) {
                return .success(try await self.write(action, body))
            } catch {
                return .failure(error)
            }
        }.value
        return try result.get()
    }

    func write<T: Sendable>(
        _ action: String, _ body: @escaping @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await database.write(body)
        } catch {
            throw ImageStore.mapped(error, action)
        }
    }

    func read<T: Sendable>(
        _ action: String, _ body: @escaping @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await database.read(body)
        } catch {
            throw ImageStore.mapped(error, action)
        }
    }

    private static func makeBuildFolder(_ url: URL) throws(AviaryError) {
        guard mkdir(url.path, 0o700) == 0 else {
            throw AviaryError(
                errno == EEXIST ? .conflict : .internal,
                message: "Aviary could not create the build folder \(url.lastPathComponent): "
                    + "\(String(cString: strerror(errno))).")
        }
    }

    private static func children(of folder: URL) throws(AviaryError) -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        } catch {
            throw AviaryError(
                .internal, message: "Aviary could not list \(folder.lastPathComponent): \(error)")
        }
    }

    /// The installed packages of the guest's manifest, each with its architecture.
    static func packages(_ manifest: GuestManifest) -> ImageManifest.Packages {
        var runtimes: [String: String] = [:]
        for entry in manifest.runtimeVersions { runtimes[entry.name] = entry.version }
        return ImageManifest.Packages(
            installed: manifest.packages.map {
                ImageManifest.Package(
                    name: $0.name, version: $0.version, architecture: $0.architecture)
            },
            runtimes: runtimes)
    }

    /// The setuid and setgid files of the guest's manifest, with the modes the guest read. The
    /// two bits come from the mode, which the wire message has already checked.
    static func setuid(_ manifest: GuestManifest) -> [ImageManifest.SetuidFile] {
        manifest.setuidFiles.map {
            ImageManifest.SetuidFile(
                path: $0.path, mode: $0.mode, setuid: $0.setuid, setgid: $0.setgid)
        }
    }

    /// The manifest as the `manifest` column holds it.
    static func record(of manifest: ImageManifest) throws -> RecordJSON {
        try JSONDecoder().decode(RecordJSON.self, from: manifest.canonicalJSON())
    }

    /// Writes each pause and its end into the build's log, which the build's page and the CLI
    /// show. The step's clock stops by `pausedTime`.
    private static func reportPauses(
        _ session: any BuildVMSession, _ answers: GuestAnswers, _ log: BuildLog,
        _ logFailure: @Sendable () -> String?
    ) async {
        var shown: String?
        while !Task.isCancelled {
            let text = pauseText(await session.pauseReasons(), logFailure: logFailure())
            if text != shown {
                answers.isPaused = text != nil
                log.note(text ?? "The pause ended; the build goes on.")
                shown = text
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    static func pauseText(_ reasons: Set<VMPauseReason>, logFailure: String?) -> String? {
        if reasons.contains(.log) {
            let resume = "choose Resume (`aviary image resume`)"
            guard let failure = logFailure else {
                return "Paused: Aviary could not write its log. If it does not go on by "
                    + "itself, \(resume)."
            }
            if failure == LogHealth.stalledReason {
                return "Paused: a write of Aviary's log did not return (a slow write). The "
                    + "build goes on by itself once the log writes again; or \(resume)."
            }
            if failure.hasPrefix(LogHealth.diskFullReason) {
                return "Paused: the disk is full, so Aviary cannot write its log. Free some "
                    + "space, then \(resume)."
            }
            return "Paused: Aviary could not write its log (write error: \(failure)). To try "
                + "again, \(resume)."
        }
        if reasons.contains(.disk) {
            return "Paused: the Mac's disk is nearly full. Free some space and the build goes on."
        }
        if reasons.contains(.sleep) {
            return "Paused: the Mac is going to sleep. The build goes on after it wakes."
        }
        return nil
    }

    static func describe(_ line: ImageLine) -> String {
        switch line.kind {
        case .project:
            "the Golden Image of project \(line.projectId ?? "-") for \(line.agentId ?? "-")"
        case .base:
            "the base image \(line.baseDefinition ?? "-") for \(line.agentId ?? "-")"
        }
    }

    static func describe(_ record: GuestChannelRecord) -> String? {
        switch record {
        case .connected, .disconnected, .hello, .responding:
            nil
        case .incompatibleGuest(let message):
            message
        case .refused(let port, let message):
            "The host refused what the guest sent on port \(port.rawValue): \(message)"
        case .noResponse:
            // Reported, never a failure of its own.
            "\(GuestChannels.noResponseMessage) The build goes on waiting."
        case .rateLimited(let port):
            "The guest went over its rate limit on port \(port.rawValue)."
        case .eventGap(let gap):
            "Step output events \(gap.lowerBound) to \(gap.upperBound) were lost."
        }
    }

    static func describe(_ message: GuestControlMessage) -> String {
        switch message {
        case .status(let status): "status \"\(status.state)\""
        case .stepResult(let result): "the result of step \(result.index)"
        default: message.typeName
        }
    }

    static func describeAnswers(_ lost: ClosedRange<Int>) -> String {
        lost.count == 1
            ? "answer \(lost.lowerBound)" : "answers \(lost.lowerBound) to \(lost.upperBound)"
    }

    /// The refusal of a message that breaks a limit of the guest protocol, naming the field and
    /// the limit; nil for a message within every limit.
    static func limitRefusal(_ message: HostControlMessage) -> String? {
        do {
            try message.validate()
            return nil
        } catch {}
        func over(_ what: String, _ size: Int, _ limit: Int, _ unit: String) -> String {
            "\(what) is \(size) \(unit), more than the guest protocol's limit of \(limit) "
                + "\(unit), so it was not sent."
        }
        switch message {
        case .provisionStep(let step):
            if step.script.utf8.count > GuestLimits.scriptBytes {
                return over(
                    "The script of step \(step.index) \"\(step.name)\"", step.script.utf8.count,
                    GuestLimits.scriptBytes, "bytes")
            }
            if step.name.utf8.count > GuestLimits.stepNameBytes {
                return over(
                    "The name of step \(step.index)", step.name.utf8.count,
                    GuestLimits.stepNameBytes, "bytes")
            }
        case .configureBuild(let configure):
            if configure.environment.count > GuestLimits.environmentEntries {
                return over(
                    "The build's environment", configure.environment.count,
                    GuestLimits.environmentEntries, "entries")
            }
            for (name, value) in configure.environment.sorted(by: { $0.key < $1.key }) {
                if name.utf8.count > GuestLimits.environmentNameBytes {
                    return over(
                        "The name of the environment variable \(name.prefix(32))",
                        name.utf8.count, GuestLimits.environmentNameBytes, "bytes")
                }
                if value.utf8.count > GuestLimits.environmentValueBytes {
                    return over(
                        "The value of the environment variable \(name)", value.utf8.count,
                        GuestLimits.environmentValueBytes, "bytes")
                }
            }
            if configure.caCertificate.utf8.count > GuestLimits.caCertificateBytes {
                return over(
                    "The build's CA certificate", configure.caCertificate.utf8.count,
                    GuestLimits.caCertificateBytes, "bytes")
            }
        case .cleanImage(let clean):
            if clean.projectPath.utf8.count > GuestLimits.pathBytes {
                return over(
                    "The project path", clean.projectPath.utf8.count, GuestLimits.pathBytes,
                    "bytes")
            }
        case .collectManifest, .poweroff, .configureRun, .startAgent, .signal, .flush,
            .contextList, .contextRead, .configureSession, .accessAnswer, .containerWatch,
            .containerLogWatch, .containerAction, .sshAgentReply:
            // Run and session messages are not sent by a build; the generic check below names
            // the field.
            break
        }
        // Not a size: a value the protocol does not take, for example a control character in a
        // name. The check's own words name the field.
        do {
            try message.validate()
            return nil
        } catch {
            return "The \(message.typeName) message breaks a rule of the guest protocol, so it "
                + "was not sent: \(error.message)"
        }
    }

    static func describeExit(_ result: StepResult) -> String {
        switch result.exitCode {
        case -1: "The step was killed or ran past its timeout."
        case 127: "The step could not start (exit code 127)."
        default: "The step exited with code \(result.exitCode)."
        }
    }

    static func describeSeconds(_ seconds: Int) -> String {
        if seconds % 3600 == 0 { return "\(seconds / 3600) h" }
        if seconds % 60 == 0 { return "\(seconds / 60) min" }
        return "\(seconds) s"
    }

    static func describe(_ duration: Duration) -> String {
        describeSeconds(Int(duration.components.seconds))
    }
}

// MARK: Golden Images

/// What one Golden Image build of a project needs.
public struct GoldenBuildRequest: Sendable {
    public var projectId: String
    /// The agent the image is for; its verify command runs last.
    public var agent: AgentDefinition
    /// The project's absolute path on the Mac: `cleanImage` checks that nothing under it exists
    /// in the image.
    public var projectPath: String
    /// The project's image section with defaults applied, or nil when the project has no image
    /// section. Then the base image is used and nothing is built.
    public var image: EffectiveImage?
    /// The configuration schema version of the project file.
    public var configSchema: Int
    /// The `configHash` of the configuration the build read.
    public var configHash: String
    public var trigger: BuildTrigger
    /// `advanced.keepVM`.
    public var keepVM: Bool
    /// `images.keepVersions`.
    public var keepVersions: Int
    public var profile: BuildVMProfile

    public init(
        projectId: String, agent: AgentDefinition, projectPath: String, image: EffectiveImage?,
        configSchema: Int, configHash: String, trigger: BuildTrigger = .manual,
        keepVM: Bool = false, keepVersions: Int = ImageSettings.defaultKeepVersions,
        profile: BuildVMProfile = .small
    ) {
        self.projectId = projectId
        self.agent = agent
        self.projectPath = projectPath
        self.image = image
        self.configSchema = configSchema
        self.configHash = configHash
        self.trigger = trigger
        self.keepVM = keepVM
        self.keepVersions = keepVersions
        self.profile = profile
    }
}

/// What a Golden Image request led to.
public enum GoldenBuildOutcome: Sendable, Equatable {
    /// The project has no image section: its VMs use this base image, and nothing is built.
    case usesBase(Image)
    /// A Ready version with the key exists and is current now; nothing is built.
    case reused(Image)
    /// A build ran.
    case built(BuildReport)
}

/// Step 1 for a project: resolve, then hand the build to the driver.
public struct GoldenImageBuilder: Sendable {
    public let driver: BuildDriver
    /// The guest binary in the app bundle; its digest is part of the key.
    public let guest: GuestBinary
    let ids: ULIDGenerator

    public init(driver: BuildDriver, guest: GuestBinary, ids: ULIDGenerator = ULIDGenerator()) {
        self.driver = driver
        self.guest = guest
        self.ids = ids
    }

    /// What step 1 decides.
    public enum Resolution: Sendable {
        case usesBase(Image)
        case reused(Image)
        case build(BuildJob)
    }

    /// Resolves the request and builds when needed.
    ///
    /// Throws, recording nothing, when there is no base image, when the image section uses a
    /// section v1 cannot build, and when the volume has less than 13 GB free.
    public func build(_ request: GoldenBuildRequest) async throws(AviaryError)
        -> GoldenBuildOutcome
    {
        switch try await resolve(request) {
        case .usesBase(let base): return .usesBase(base)
        case .reused(let image): return .reused(image)
        case .build(let job): return .built(try await driver.submit(job))
        }
    }

    /// Read the base image's current Ready version, compute the key, and make
    /// a Ready version with that key current when one exists.
    public func resolve(_ request: GoldenBuildRequest) async throws(AviaryError) -> Resolution {
        let baseName = request.image?.base ?? EffectiveImage.linuxBase
        let agentId = request.agent.id
        let baseLine = ImageLine.base(baseDefinition: baseName, agentId: agentId, guest: .linux)
        let found = try await driver.read("read the base image") { db in
            try db.currentImage(in: baseLine)
        }
        guard let base = found, base.state == .ready,
            let baseDigest = ImageStore.plainDigest(base.digest),
            let baseID = BaseImageID(rawValue: base.id)
        else {
            throw AviaryError(.imageMissing, message: ImageStore.noBaseMessage)
        }
        let baseIsGone = !driver.store.hasDisk(base)
        guard let image = request.image else {
            if baseIsGone {
                throw AviaryError(.imageMissing, message: ImageStore.goneMessage(base))
            }
            return .usesBase(base)
        }
        // Refused before anything is recorded, like any other image section v1
        // cannot build.
        let network = try BuildNetworkPolicy(image, agentId: agentId)

        let key = try ImageKey.compute(
            ImageKey.Inputs(
                image: image, baseImageDigest: baseDigest, guestBinarySHA256: guest.sha256))
        let line = ImageLine.project(projectId: request.projectId, agentId: agentId, guest: .linux)
        let store = driver.store
        let reused: Image? = try await driver.write("reuse the ready version") { db in
            try store.reuseVersion(db, withKey: key, in: line)
        }
        if let reused { return .reused(reused) }
        // Only a build needs the base's files.
        if baseIsGone { throw AviaryError(.imageMissing, message: ImageStore.goneMessage(base)) }

        var steps = try StepFormat.plan(for: image)
        steps.append(BuildJob.agentVerifyStep(request.agent, index: steps.count + 1))
        guard request.projectPath.hasPrefix("/") else {
            throw AviaryError(
                .internal, message: "The project path \"\(request.projectPath)\" is not absolute.")
        }
        try driver.checkFreeSpace()
        guard image.diskBytes > 0 else {
            throw AviaryError(.configInvalid, message: "image.disk must be larger than zero.")
        }
        let job = BuildJob(
            buildId: BuildID(generator: ids), line: line, trigger: request.trigger,
            imageKey: key, imageId: .golden(ImageID(generator: ids)), role: .goldenBuild,
            vmImageId: .base(baseID), sourceDisk: try driver.store.disk(of: base),
            diskBytes: UInt64(image.diskBytes), steps: steps, cleanPath: request.projectPath,
            base: ImageManifest.BaseReference(
                id: base.id, version: base.version, digest: baseDigest),
            configSchema: request.configSchema, configHash: request.configHash,
            guestVersion: guest.version,
            agentVersion: Self.agentVersion(of: base, agent: request.agent),
            keepVM: request.keepVM, keepVersions: request.keepVersions,
            profile: request.profile, network: network)
        return .build(job)
    }

    /// The agent's version inside a Golden Image: the one its base image recorded.
    // The agent is installed in the base image and a Golden Image
    // inherits it. When the base's manifest cannot be read, the definition's pinned version is
    // used.
    static func agentVersion(of base: Image, agent: AgentDefinition) -> String {
        if let record = base.manifest, let data = try? JSONEncoder().encode(record),
            let manifest = try? ImageManifest.decode(data)
        {
            return manifest.agentVersion
        }
        return agent.install.version
    }
}

// MARK: Guest answers

/// The guest's control answers, read by one pump task and taken by the driver one at a time,
/// with a deadline that loses no message: only one of the answer, the deadline and the cancel
/// ever resumes a waiter.
final class GuestAnswers: Sendable {
    enum Next: Sendable {
        case message(GuestControlMessage)
        /// The VM's channels closed: no answer comes any more.
        case ended
        /// Answers of the guest that never arrived (`GuestChannelNotice.answersLost`).
        case answersLost(ClosedRange<Int>)
        case timedOut
        case cancelled
    }

    private struct Waiter {
        var id: Int
        var continuation: CheckedContinuation<Next, Never>
    }

    private struct State {
        var queue: [GuestControlMessage] = []
        var finished = false
        var waiter: Waiter?
        var nextID = 0
        /// The wait whose deadline passed before it began to wait.
        var expired: Int?
        /// Answers lost since the last wait took the loss.
        var lost: ClosedRange<Int>?
    }

    private let state = Mutex(State())
    private let clock: any TelemetryClock
    private let paused = Mutex(false)

    /// True while the build VM is paused, as last seen.
    var isPaused: Bool {
        get { paused.withLock { $0 } }
        set { paused.withLock { $0 = newValue } }
    }

    init(clock: any TelemetryClock) {
        self.clock = clock
    }

    func put(_ message: GuestControlMessage) {
        let waiter = state.withLock { state -> Waiter? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.queue.append(message)
            return nil
        }
        waiter?.continuation.resume(returning: .message(message))
    }

    /// Records answers that never arrived. The wait that runs now, or the next one, ends with
    /// `.answersLost`, after the answers that arrived before the loss.
    func lose(_ range: ClosedRange<Int>) {
        let ready = state.withLock { state -> (Waiter, ClosedRange<Int>)? in
            let lost =
                state.lost.map {
                    min($0.lowerBound, range.lowerBound)...max($0.upperBound, range.upperBound)
                } ?? range
            // A waiter is there only while the queue is empty.
            guard let waiter = state.waiter else {
                state.lost = lost
                return nil
            }
            state.waiter = nil
            state.lost = nil
            return (waiter, lost)
        }
        if let (waiter, lost) = ready {
            waiter.continuation.resume(returning: .answersLost(lost))
        }
    }

    func finish() {
        let waiter = state.withLock { state -> Waiter? in
            state.finished = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.continuation.resume(returning: .ended)
    }

    /// The next answer, waiting at most `timeout`.
    func next(timeout: Duration) async -> Next {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        let clock = self.clock
        let timer = Task { [weak self] in
            do {
                try await clock.sleep(for: max(timeout, .zero))
            } catch {
                return
            }
            self?.resume(id, with: .timedOut)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Next, Never>) in
                let ready = state.withLock { state -> Next? in
                    if !state.queue.isEmpty { return .message(state.queue.removeFirst()) }
                    if let lost = state.lost {
                        state.lost = nil
                        return .answersLost(lost)
                    }
                    if state.finished { return .ended }
                    if Task.isCancelled { return .cancelled }
                    if state.expired == id { return .timedOut }
                    state.waiter = Waiter(id: id, continuation: continuation)
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            self.resume(id, with: .cancelled)
        }
    }

    private func resume(_ id: Int, with value: Next) {
        let waiter = state.withLock { state -> Waiter? in
            guard let waiter = state.waiter, waiter.id == id else {
                // The deadline came before the wait began: the wait ends at once when it does.
                if case .timedOut = value { state.expired = id }
                return nil
            }
            state.waiter = nil
            return waiter
        }
        waiter?.continuation.resume(returning: value)
    }
}
