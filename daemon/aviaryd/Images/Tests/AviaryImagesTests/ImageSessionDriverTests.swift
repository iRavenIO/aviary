import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryTestSupport
import AviaryVM
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryImages

// MARK: Fakes

/// What the fake guest of a session answers.
struct SessionScript: Sendable {
    var configureAnswer: GuestControlMessage = .ready
    var protocolNumber = GuestProtocol.current
    var foundFiles: [String] = []
    var privilegeFault: String?
    var cleanFails = false
    var poweroff: BuildVMStop = .clean
    /// When set, the guest answers `collectManifest` only once the gate opens.
    var manifestGate: TestGate?
}

/// Holds whoever waits on it until `open`.
final class TestGate: Sendable {
    private let state = Mutex((open: false, waiters: [CheckedContinuation<Void, Never>]()))

    func wait() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let go = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiters.append(waiter)
                return false
            }
            if go { waiter.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state in
            state.open = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// Build gateways that keep the plans registered now and run a hook inside `register`.
final class SessionGateways: BuildGateways {
    private let state = Mutex(
        (plans: Set<BuildID>(), onRegister: (@Sendable (BuildID) -> Void)?.none))

    var plans: Set<BuildID> { state.withLock { $0.plans } }
    func onRegister(_ hook: @escaping @Sendable (BuildID) -> Void) {
        state.withLock { $0.onRegister = hook }
    }

    func register(_ policy: BuildNetworkPolicy, build: BuildID) throws(AviaryError) {
        let hook = state.withLock { state in
            state.plans.insert(build)
            return state.onRegister
        }
        hook?(build)
    }
    func caCertificate(build: BuildID) throws(AviaryError) -> String? { nil }
    func stoppedMessage(build: BuildID) -> String? { nil }
    func release(build: BuildID) async { state.withLock { _ = $0.plans.remove(build) } }
}

/// A shell connection that echoes nothing and ends on close.
final class FakeShellConnection: GuestConnection {
    private let closed = Mutex(false)
    var isClosed: Bool { closed.withLock { $0 } }
    func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        while !isClosed { await steadyPause(.milliseconds(5)) }
        return []
    }
    func write(_ bytes: [UInt8]) async throws(AviaryError) {}
    func close() { closed.withLock { $0 = true } }
}

final class FakeSessionVM: ImageSessionVM {
    let vmID: VMID
    let disk: URL
    let inbound: AsyncStream<GuestControlMessage>
    let script: SessionScript
    private let continuation: AsyncStream<GuestControlMessage>.Continuation
    private let state = Mutex((sent: [HostControlMessage](), stopped: false, shells: 0))

    init(vmID: VMID, disk: URL, script: SessionScript) {
        self.vmID = vmID
        self.disk = disk
        self.script = script
        (inbound, continuation) = AsyncStream.makeStream()
    }

    var sent: [HostControlMessage] { state.withLock { $0.sent } }
    var stopped: Bool { state.withLock { $0.stopped } }
    var shells: Int { state.withLock { $0.shells } }

    func waitForHello() async throws(AviaryError) -> GuestHello {
        GuestHello(
            protocolNumber: script.protocolNumber, guestVersion: "0.1.0", os: "Ubuntu 24.04 LTS",
            bootTime: 1, imageId: "")
    }

    func send(_ message: HostControlMessage) async throws(AviaryError) {
        state.withLock { $0.sent.append(message) }
        switch message {
        case .configureSession:
            continuation.yield(script.configureAnswer)
        case .cleanImage:
            if script.cleanFails {
                continuation.yield(.status(GuestStatus(state: "cleanFailed")))
            } else {
                continuation.yield(
                    .sessionCleaned(
                        SessionCleaned(
                            foundFiles: script.foundFiles, privilegeFault: script.privilegeFault)))
            }
        case .collectManifest:
            if let gate = script.manifestGate { await gate.wait() }
            continuation.yield(
                .manifest(
                    GuestManifest(
                        packages: [
                            ManifestPackage(name: "bash", version: "5.2", architecture: "arm64")
                        ], runtimeVersions: [], setuidFiles: [])))
        default:
            break
        }
    }

    func powerOff() async -> BuildVMStop {
        continuation.finish()
        return script.poweroff
    }

    func stop() async -> String? {
        state.withLock { $0.stopped = true }
        continuation.finish()
        return nil
    }

    func openShell(rows: Int, columns: Int) async throws(AviaryError) -> any GuestConnection {
        state.withLock { $0.shells += 1 }
        return FakeShellConnection()
    }
}

/// Clones the source disk into the build folder and makes the VM's share, as the VM manager.
final class FakeSessionHost: ImageSessionHost {
    let folder: DataFolder
    private let state = Mutex((script: SessionScript(), vms: [FakeSessionVM](), next: 1))

    init(folder: DataFolder) { self.folder = folder }

    func set(_ script: SessionScript) { state.withLock { $0.script = script } }
    var last: FakeSessionVM? { state.withLock { $0.vms.last } }

    func startSessionVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any ImageSessionVM
    {
        guard request.role == .imageSession, let build = request.buildId else {
            throw AviaryError(.internal, message: "Not a session VM.")
        }
        let (script, number) = state.withLock { state in
            defer { state.next += 1 }
            return (state.script, state.next)
        }
        let vmID = VMID(number: number)!
        let disk = folder.buildFolder(build).appendingPathComponent(VMManager.diskFileName)
        do {
            try FileManager.default.createDirectory(
                at: folder.buildFolder(build), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: request.sourceDisk, to: disk)
            try FileManager.default.createDirectory(
                at: try folder.shareFolder(vmID), withIntermediateDirectories: true)
        } catch {
            throw AviaryError(.internal, message: "The fake clone failed: \(error)")
        }
        let vm = FakeSessionVM(vmID: vmID, disk: disk, script: script)
        state.withLock { $0.vms.append(vm) }
        return vm
    }
}

struct FakeShare: VerifiedShareFolder {
    func verify() throws(AviaryError) {}
}

/// Writes one file into the share, as the workspace copy does.
struct FakeSessionWorkspace: ImageSessionWorkspace {
    let folder: DataFolder
    func share(projectRoot: String) async throws(AviaryError) -> any VerifiedShareFolder {
        FakeShare()
    }
    func copy(_ project: any VerifiedShareFolder, session: BuildID, into vm: VMID)
        async throws(AviaryError)
    {
        do {
            try Data("x".utf8).write(
                to: try folder.shareFolder(vm).appendingPathComponent("README"))
        } catch {
            throw AviaryError(.internal, message: "The fake copy failed: \(error)")
        }
    }
}

// MARK: Tests

/// Image sessions: the session rows.
@Suite(.ownThreads) struct ImageSessionDriverTests {
    private static let generator = ULIDGenerator()
    private static let agent = "claude-code"

    final class Harness: @unchecked Sendable {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase
        let project: CustomImageProject
        let store: CustomImageStore
        let host: FakeSessionHost
        let queue = BuildQueue()
        let clock = TestClock()
        let free = TestFreeSpace(100 * gib)
        let baseDisk: URL
        let driver: ImageSessionDriver

        let gateways = SessionGateways()

        init(idleLimit: Duration = ImageSessionDriver.idleLimit) async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-isess-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            folder = try DataFolder.open(home: home.appendingPathComponent("data"))
            database = try AviaryDatabase(folder: folder)
            let root = home.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            project = CustomImageProject(
                id: "p-abc123", path: try #require(CustomImageStore.canonicalPath(root.path)))
            try await database.write { [project] db in
                try db.insertProject(
                    Project(
                        id: project.id, path: project.path, name: "p", configValid: true,
                        createdAt: 5))
            }
            baseDisk = home.appendingPathComponent("base.raw")
            try Data([1, 2, 3, 4]).write(to: baseDisk)
            store = CustomImageStore(
                folder: folder, database: database,
                findProject: { [project] path in path == project.path ? project.id : nil },
                sourceInUse: { _ in false })
            host = FakeSessionHost(folder: folder)
            driver = ImageSessionDriver(
                folder: folder, store: store, host: host,
                workspace: FakeSessionWorkspace(folder: folder), queue: queue,
                gateways: gateways, freeBytes: free.function, clock: clock, idleLimit: idleLimit,
                sessions: OwnThreads.executor)
        }

        func plan(tag: String? = "web") -> ImageSessionPlan {
            ImageSessionPlan(
                project: project, agentId: ImageSessionDriverTests.agent, mode: .new, source: nil,
                baseImageId: "base_x",
                startImage: .base(BaseImageID(generator: ImageSessionDriverTests.generator)),
                sourceDisk: baseDisk, tag: tag, network: .base, guestVersion: "0.1.0",
                agentVersion: "1.0.0")
        }

        /// Starts a session and waits until it is ready.
        func ready(_ script: SessionScript = SessionScript(), plan: ImageSessionPlan? = nil)
            async throws -> BuildID
        {
            host.set(script)
            let id = try await driver.start(plan ?? self.plan())
            let driver = driver
            #expect(await eventually { (try? driver.status(id).state) == .ready })
            return id
        }

        func ended(_ id: BuildID) async -> Bool {
            let driver = driver
            return await eventually {
                guard let state = try? driver.status(id).state else { return false }
                return state == .failed || state == .done
            }
        }

        func remove() async {
            for child
                in (try? FileManager.default.contentsOfDirectory(
                    at: folder.customImages, includingPropertiesForKeys: nil)) ?? []
            {
                try? DiskOps.unseal(folder: child)
            }
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    @Test func aSessionStartsReadyWithTheProjectMounted() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        let vm = try #require(h.host.last)
        guard case .configureSession(let configure) = vm.sent.first else {
            Issue.record("The first message was not configureSession: \(vm.sent)")
            return
        }
        #expect(configure.mountPath == h.project.path)
        #expect(configure.idleSeconds == 7_200)
        #expect(exists(try h.folder.shareFolder(vm.vmID).appendingPathComponent("README")))
        #expect(await h.queue.runningCount == 1)
        try await h.driver.cancel(id)
    }

    /// Security negative test: below the free-space threshold nothing starts.
    @Test func aSessionBelowTheFreeSpaceThresholdIsRefused() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        h.free.set(5 * gib)
        await #expect(throws: AviaryError.self) { _ = try await h.driver.start(h.plan()) }
        #expect(h.host.last == nil)
        #expect(await h.queue.runningCount == 0)
        let building = h.folder.buildingImages.path
        #expect((try? FileManager.default.contentsOfDirectory(atPath: building)) ?? [] == [])
    }

    /// Security negative test: one session at a time, and it holds the build queue's turn.
    @Test func aSecondSessionIsRefusedAndTheQueueIsHeld() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        do {
            _ = try await h.driver.start(h.plan())
            Issue.record("A second session started.")
        } catch {
            #expect(error.code == .conflict)
        }
        #expect(await h.queue.runningCount == 1)
        try await h.driver.cancel(id)
        #expect(await h.queue.runningCount == 0)
        _ = try await h.ready()
    }

    /// Security negative test: a privilege fault refuses Create, also with the confirm, and ends
    /// the session with nothing saved.
    @Test func aPrivilegeFaultRefusesCreate() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        var script = SessionScript()
        script.privilegeFault = "the agent user is in group sudo"
        let id = try await h.ready(script)
        let vm = try #require(h.host.last)
        let reply = try await h.driver.create(id, tag: nil, allowFoundFiles: true)
        #expect(reply.imageId == nil)
        #expect(reply.privilegeFault == "the agent user is in group sudo")
        #expect(try h.driver.status(id).state == .failed)
        #expect(vm.stopped)
        #expect(!exists(h.folder.buildFolder(id)))
        #expect(try await h.store.list(projectId: h.project.id, agentId: Self.agent).isEmpty)
        await #expect(throws: AviaryError.self) {
            _ = try await h.driver.create(id, tag: nil, allowFoundFiles: true)
        }
    }

    /// Security negative test: found credential files block Create without the confirm; the
    /// session stays, and a Create with the confirm seals it.
    @Test func foundFilesBlockCreateUntilConfirmed() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        var script = SessionScript()
        script.foundFiles = ["/root/.npmrc"]
        let id = try await h.ready(script)
        let vm = try #require(h.host.last)
        let first = try await h.driver.create(id, tag: nil, allowFoundFiles: false)
        #expect(first.imageId == nil)
        #expect(first.foundFiles == ["/root/.npmrc"])
        let status = try h.driver.status(id)
        #expect(status.state == .ready)
        #expect(status.foundFiles == ["/root/.npmrc"])
        #expect(!vm.stopped)
        #expect(exists(h.folder.buildFolder(id)))
        #expect(try await h.store.list(projectId: h.project.id, agentId: Self.agent).isEmpty)
        // Cleaned: no shell opens any more.
        await #expect(throws: AviaryError.self) {
            _ = try await h.driver.openShell(id, rows: 24, columns: 80)
        }
        let second = try await h.driver.create(id, tag: nil, allowFoundFiles: true)
        let imageId = try #require(second.imageId)
        #expect(second.version == "v0.0.1")
        #expect(try h.driver.status(id).state == .done)
        let rows = try await h.store.list(projectId: h.project.id, agentId: Self.agent)
        #expect(rows.map(\.image.id) == [imageId])
        #expect(rows.first?.image.tag == "web")
        // The guest cleaned once: one cleanImage for two Creates.
        #expect(vm.sent.filter { if case .cleanImage = $0 { true } else { false } }.count == 1)
    }

    /// Security negative test: the project share is gone before the seal, and after Create.
    @Test func createDeletesTheShareAndSeals() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        let vm = try #require(h.host.last)
        let share = try h.folder.shareFolder(vm.vmID)
        #expect(exists(share))
        let reply = try await h.driver.create(id, tag: nil, allowFoundFiles: false)
        let imageId = try #require(reply.imageId)
        #expect(!exists(share))
        #expect(!exists(h.folder.buildFolder(id)))
        #expect(exists(h.folder.customImageFolder(imageId)))
        #expect(await h.queue.runningCount == 0)
        let sent = vm.sent.map { message -> String in
            switch message {
            case .cleanImage(let clean): "clean \(clean.projectPath)"
            case .collectManifest: "manifest"
            case .configureSession: "configure"
            default: "other"
            }
        }
        #expect(sent == ["configure", "clean \(h.project.path)", "manifest"])
    }

    /// A guest that cannot clean (the project folder is still in the image): nothing is saved.
    @Test func aFailedCleanEndsTheSession() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        var script = SessionScript()
        script.cleanFails = true
        let id = try await h.ready(script)
        await #expect(throws: AviaryError.self) {
            _ = try await h.driver.create(id, tag: nil, allowFoundFiles: true)
        }
        #expect(try h.driver.status(id).state == .failed)
        #expect(!exists(h.folder.buildFolder(id)))
    }

    /// Security negative test: Cancel deletes the disk and the share.
    @Test func cancelDeletesTheDiskAndTheShare() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        let vm = try #require(h.host.last)
        let share = try h.folder.shareFolder(vm.vmID)
        #expect(exists(h.folder.buildFolder(id).appendingPathComponent(VMManager.diskFileName)))
        try await h.driver.cancel(id)
        #expect(vm.stopped)
        #expect(!exists(h.folder.buildFolder(id)))
        #expect(!exists(share))
        #expect(try h.driver.status(id).state == .failed)
        await #expect(throws: AviaryError.self) {
            _ = try await h.driver.openShell(id, rows: 24, columns: 80)
        }
    }

    /// Security negative test: after the idle limit with no shell input the session ends and
    /// its disk is deleted. Driven by the test clock.
    @Test func theIdleLimitEndsTheSession() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        let clock = h.clock
        #expect(await eventually { clock.sleepers(atLeast: .seconds(3_600)) > 0 })
        clock.advance(by: .seconds(3_600))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(try h.driver.status(id).state == .ready)
        clock.advance(by: .seconds(3_600))
        #expect(await h.ended(id))
        let build = h.folder.buildFolder(id)
        #expect(await eventually { !exists(build) })
        #expect(h.host.last?.stopped == true)
        let queue = h.queue
        #expect(await eventually { await queue.runningCount == 0 })
    }

    /// Security negative test: a daemon stop ends every session and deletes its folder.
    @Test func endAllEndsTheSession() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        await h.driver.endAll()
        #expect(try h.driver.status(id).state == .failed)
        #expect(!exists(h.folder.buildFolder(id)))
    }

    /// Security negative test: a session has no build row, so after a daemon death the restart
    /// sweep of `images/.building/` deletes its folder.
    @Test func theRestartSweepDeletesASessionFolder() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        #expect(exists(h.folder.buildFolder(id)))
        let builds = BuildDriver(
            folder: h.folder, database: h.database,
            host: FakeBuildHost(folder: h.folder, clock: h.clock),
            queue: BuildQueue(), freeBytes: h.free.function, clock: h.clock)
        _ = try await builds.sweepBuildFolders()
        #expect(!exists(h.folder.buildFolder(id)))
        try await h.driver.cancel(id)
    }

    @Test func shellsOpenOnlyOnAReadySession() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        await #expect(throws: AviaryError.self) {
            let unknown = BuildID(generator: Self.generator)
            _ = try await h.driver.openShell(unknown, rows: 24, columns: 80)
        }
        let id = try await h.ready()
        await #expect(throws: AviaryError.self) {
            _ = try await h.driver.openShell(id, rows: 0, columns: 80)
        }
        let client = try await h.driver.openShell(id, rows: 24, columns: 80)
        #expect(h.host.last?.shells == 1)
        try await h.driver.cancel(id)
        try? client.close()
    }

    /// Security negative test: a bad tag, a bad agent, or an Edit whose source is of another
    /// project is refused before anything starts.
    @Test func badPlansAreRefused() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        await #expect(throws: AviaryError.self) {
            _ = try await h.driver.start(h.plan(tag: "Bad Tag"))
        }
        var badAgent = h.plan()
        badAgent.agentId = "../x"
        await #expect(throws: AviaryError.self) { _ = try await h.driver.start(badAgent) }
        var notCanonical = h.plan()
        notCanonical.project.path = h.project.path + "/../project"
        await #expect(throws: AviaryError.self) { _ = try await h.driver.start(notCanonical) }
        let otherId = CustomImageID(generator: Self.generator)
        var edit = h.plan()
        edit.mode = .edit
        edit.source = CustomImage(
            id: otherId, projectId: "p-other1", projectPath: h.project.path, agentId: Self.agent,
            baseImageId: "base_x", tag: "web", digest: String(repeating: "a", count: 64),
            sizeBytes: 4, path: "images/custom/\(otherId.rawValue)", createdAt: 7,
            buildId: "build_x")
        edit.startImage = .custom(otherId)
        await #expect(throws: AviaryError.self) { _ = try await h.driver.start(edit) }
        var newWithSource = edit
        newWithSource.mode = .new
        await #expect(throws: AviaryError.self) { _ = try await h.driver.start(newWithSource) }
        #expect(h.host.last == nil)
    }

    @Test func aTooOldGuestEndsTheSession() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        var script = SessionScript()
        script.protocolNumber = GuestProtocol.firstImageSessionProtocol - 1
        h.host.set(script)
        let id = try await h.driver.start(h.plan())
        #expect(await h.ended(id))
        #expect(try h.driver.status(id).state == .failed)
        let build = h.folder.buildFolder(id)
        #expect(await eventually { !exists(build) })
        let queue = h.queue
        #expect(await eventually { await queue.runningCount == 0 })
    }

    private static func isClean(_ message: HostControlMessage) -> Bool {
        if case .cleanImage = message { true } else { false }
    }

    /// Security negative test: a tag another series holds refuses Create before the
    /// guest clean, the hash and the install. The session stays ready, so another tag works.
    @Test func aTakenTagRefusesCreateBeforeTheClean() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let first = try await h.ready()
        _ = try #require(try await h.driver.create(first, tag: nil, allowFoundFiles: false).imageId)
        // The start refuses the taken tag too.
        do {
            _ = try await h.driver.start(h.plan())
            Issue.record("A session started with a taken tag.")
        } catch {
            #expect(error.code == .conflict)
        }
        let id = try await h.ready(plan: h.plan(tag: nil))
        let vm = try #require(h.host.last)
        do {
            _ = try await h.driver.create(id, tag: "web", allowFoundFiles: false)
            Issue.record("Create sealed with a taken tag.")
        } catch {
            #expect(error.code == .conflict)
        }
        #expect(!vm.sent.contains(where: Self.isClean))
        #expect(try h.driver.status(id).state == .ready)
        #expect(!vm.stopped)
        let reply = try await h.driver.create(id, tag: "api", allowFoundFiles: false)
        #expect(reply.imageId != nil)
        let tags = try await h.store.list(projectId: h.project.id, agentId: Self.agent)
            .map(\.image.tag)
        #expect(Set(tags) == ["web", "api"])
    }

    /// Security negative test: a daemon stop during a seal lets the seal finish. The
    /// build folder is not deleted under it and the queue's turn goes back only after it.
    @Test func endAllDuringASealLetsTheSealFinish() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let gate = TestGate()
        var script = SessionScript()
        script.manifestGate = gate
        let id = try await h.ready(script)
        let vm = try #require(h.host.last)
        let driver = h.driver
        let create = Task { try await driver.create(id, tag: nil, allowFoundFiles: false) }
        #expect(
            await eventually {
                vm.sent.contains { if case .collectManifest = $0 { true } else { false } }
            })
        let stop = Task { await driver.endAll() }
        // Not a limit: room for an endAll that does not wait to stop the VM and delete the
        // folder, which makes the seal fail. With the wait any timing passes.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(exists(h.folder.buildFolder(id)))
        #expect(!vm.stopped)
        #expect(await h.queue.runningCount == 1)
        gate.open()
        let reply = try await create.value
        await stop.value
        let imageId = try #require(reply.imageId)
        #expect(try h.driver.status(id).state == .done)
        #expect(exists(h.folder.customImageFolder(imageId)))
        let rows = try await h.store.list(projectId: h.project.id, agentId: Self.agent)
        #expect(rows.map(\.image.id) == [imageId])
        #expect(await h.queue.runningCount == 0)
    }

    /// Security negative test: a cancel between the gateway register and the mark
    /// still releases the session's network plan.
    @Test func aCancelRightAfterTheRegisterReleasesThePlan() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let driver = h.driver
        h.gateways.onRegister { id in
            // The cancel runs to its end inside the register, before the mark.
            let done = DispatchSemaphore(value: 0)
            Task(executorPreference: OwnThreads.executor) {
                try? await driver.cancel(id)
                done.signal()
            }
            done.wait()
        }
        let id = try await h.driver.start(h.plan())
        #expect(await h.ended(id))
        let gateways = h.gateways
        #expect(await eventually { gateways.plans.isEmpty })
        #expect(h.host.last == nil)
        let queue = h.queue
        #expect(await eventually { await queue.runningCount == 0 })
    }

    /// Security negative test: below the free-space threshold Create refuses before the guest
    /// clean; nothing is saved and nothing is left behind.
    @Test func aFullDiskRefusesCreateAndLeavesNothing() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let id = try await h.ready()
        let vm = try #require(h.host.last)
        h.free.set(5 * gib)
        await #expect(throws: AviaryError.self) {
            _ = try await h.driver.create(id, tag: nil, allowFoundFiles: false)
        }
        #expect(!vm.sent.contains(where: Self.isClean))
        #expect(try h.driver.status(id).state == .ready)
        #expect(try await h.store.list(projectId: h.project.id, agentId: Self.agent).isEmpty)
        let custom = h.folder.customImages.path
        #expect((try? FileManager.default.contentsOfDirectory(atPath: custom)) ?? [] == [])
        try await h.driver.cancel(id)
        #expect(!exists(h.folder.buildFolder(id)))
    }

    /// Security negative test: a golden image an open Edit session clones cannot be deleted.
    @Test func anImageAnEditSessionUsesIsNotDeleted() async throws {
        let h = try await Harness()
        defer { Task { await h.remove() } }
        let first = try await h.ready()
        let imageId = try #require(
            try await h.driver.create(first, tag: nil, allowFoundFiles: false).imageId)
        let source = try #require(
            try await h.store.list(projectId: h.project.id, agentId: Self.agent).first?.image)
        var edit = h.plan()
        edit.mode = .edit
        edit.source = source
        edit.startImage = .custom(imageId)
        edit.sourceDisk = try h.store.disk(of: source)
        let id = try await h.ready(plan: edit)
        let driver = h.driver
        let store = CustomImageStore(
            folder: h.folder, database: h.database,
            findProject: { [project = h.project] path in path == project.path ? project.id : nil },
            sourceInUse: { driver.isSourceInUse($0) })
        do {
            try await store.delete(id: imageId)
            Issue.record("A golden image an open session uses was deleted.")
        } catch {
            #expect(error.code == .conflict)
        }
        #expect(exists(h.folder.customImageFolder(imageId)))
        try await h.driver.cancel(id)
        try await store.delete(id: imageId)
        #expect(!exists(h.folder.customImageFolder(imageId)))
    }
}
