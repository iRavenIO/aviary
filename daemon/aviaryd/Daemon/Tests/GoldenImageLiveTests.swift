import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// The live golden image service (premium plan E4e): the store, the session driver and the real
// project copy behind the calls. The session VM is a fake; nothing boots.

/// A session VM that answers like a guest in session kind.
private final class LiveFakeSessionVM: ImageSessionVM {
    let vmID: VMID
    let disk: URL
    let inbound: AsyncStream<GuestControlMessage>
    private let continuation: AsyncStream<GuestControlMessage>.Continuation
    private let stoppedFlag = Mutex(false)

    init(vmID: VMID, disk: URL) {
        self.vmID = vmID
        self.disk = disk
        (inbound, continuation) = AsyncStream.makeStream()
    }

    var stopped: Bool { stoppedFlag.withLock { $0 } }

    func waitForHello() async throws(AviaryError) -> GuestHello {
        GuestHello(
            protocolNumber: GuestProtocol.current, guestVersion: "0.1.0", os: "Ubuntu",
            bootTime: 1, imageId: "")
    }

    func send(_ message: HostControlMessage) async throws(AviaryError) {
        switch message {
        case .configureSession: continuation.yield(.ready)
        case .cleanImage:
            continuation.yield(
                .sessionCleaned(SessionCleaned(foundFiles: [], privilegeFault: nil)))
        case .collectManifest:
            continuation.yield(
                .manifest(GuestManifest(packages: [], runtimeVersions: [], setuidFiles: [])))
        default: break
        }
    }

    func powerOff() async -> BuildVMStop {
        continuation.finish()
        return .clean
    }

    func stop() async -> String? {
        stoppedFlag.withLock { $0 = true }
        continuation.finish()
        return nil
    }

    func openShell(rows: Int, columns: Int) async throws(AviaryError) -> any GuestConnection {
        throw AviaryError(.invalidState, message: "No shell in this fake.")
    }
}

/// Clones the source disk into the build folder and makes the VM's share, as the VM manager.
private final class LiveFakeSessionHost: ImageSessionHost {
    let folder: DataFolder
    private let state = Mutex((vms: [LiveFakeSessionVM](), next: 1))

    init(folder: DataFolder) { self.folder = folder }

    var vms: [LiveFakeSessionVM] { state.withLock { $0.vms } }

    func startSessionVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any ImageSessionVM
    {
        guard request.role == .imageSession, let build = request.buildId,
            let share = request.share
        else {
            throw AviaryError(.internal, message: "Not a session VM with a share.")
        }
        try share.verify()
        let number = state.withLock { state in
            defer { state.next += 1 }
            return state.next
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
        let vm = LiveFakeSessionVM(vmID: vmID, disk: disk)
        state.withLock { $0.vms.append(vm) }
        return vm
    }
}

@Suite struct GoldenImageLiveTests {
    static let agent = "claude-code"
    static let generator = ULIDGenerator()

    final class Harness: @unchecked Sendable {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase
        let rootA: URL
        let rootB: URL
        let projectA: CustomImageProject
        let projectB: CustomImageProject
        let host: LiveFakeSessionHostBox
        let queue = BuildQueue()
        let service: LiveGoldenImages

        init() async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-glive-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            folder = try DataFolder.open(home: home.appendingPathComponent("data"))
            database = try AviaryDatabase(folder: folder)
            rootA = home.appendingPathComponent("work/a", isDirectory: true)
            rootB = home.appendingPathComponent("work/b", isDirectory: true)
            for root in [rootA, rootB] {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try Data("hello\n".utf8).write(to: root.appendingPathComponent("README.md"))
            }
            projectA = CustomImageProject(
                id: "p-aaa111", path: try #require(CustomImageStore.canonicalPath(rootA.path)))
            projectB = CustomImageProject(
                id: "p-bbb222", path: try #require(CustomImageStore.canonicalPath(rootB.path)))
            let projects = [projectA, projectB]
            try await database.write { db in
                for project in projects {
                    try db.insertProject(
                        Project(
                            id: project.id, path: project.path, name: project.id,
                            configValid: true, createdAt: 5))
                }
            }
            // The current ready base of the agent's base line, with its disk.
            let baseID = BaseImageID(generator: GoldenImageLiveTests.generator)
            let base = Image(
                id: baseID.rawValue, kind: .base, baseDefinition: EffectiveImage.linuxBase,
                agentId: GoldenImageLiveTests.agent, guest: .linux, version: 1,
                imageKey: String(repeating: "k", count: 64),
                digest: String(repeating: "e", count: 64), state: .ready, current: true,
                path: ImageStore.relativePath(of: AnyImageID.base(baseID)),
                builtAt: 1_700_000_000_000_000)
            try await database.write { db in try base.insert(db) }
            let baseDisk = try ImageStore(folder: folder).disk(of: base)
            try FileManager.default.createDirectory(
                at: baseDisk.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3, 4]).write(to: baseDisk)

            let find: CustomImageStore.ProjectFinder = { path in
                projects.first { $0.path == path }?.id
            }
            let fakeHost = LiveFakeSessionHost(folder: folder)
            host = LiveFakeSessionHostBox(fakeHost)
            let forbidden = ForbiddenFolders(
                homeFolder: home.appendingPathComponent("home").path,
                configRoot: home.appendingPathComponent("home/.aviary").path,
                dataFolder: folder.root.path,
                systemFolders: [home.appendingPathComponent("sys").path])
            let driver = ImageSessionDriver(
                folder: folder,
                store: CustomImageStore(folder: folder, database: database, findProject: find),
                host: fakeHost,
                workspace: LiveSessionWorkspace(
                    data: folder, forbidden: forbidden,
                    rules: { _ throws(AviaryError) in SessionCopyRules() }),
                queue: queue, freeBytes: { () throws(AviaryError) -> UInt64 in 1 << 40 })
            service = LiveGoldenImages(
                store: CustomImageStore(
                    folder: folder, database: database, findProject: find,
                    sourceInUse: { driver.isSourceInUse($0) }),
                driver: driver, database: database, folder: folder, guestVersion: "0.1.0",
                agentVersion: { (id: String) throws(AviaryError) -> String in
                    guard id == GoldenImageLiveTests.agent else {
                        throw AviaryError(.notFound, message: "The agent \(id) does not exist.")
                    }
                    return "1.0.0"
                },
                settings: { _ async throws(AviaryError) -> GoldenSessionSettings in
                    GoldenSessionSettings(baseDefinition: EffectiveImage.linuxBase, network: .base)
                })
        }

        func start(
            _ root: URL, mode: ImageSessionMode = .new, source: CustomImageID? = nil,
            agent: String = GoldenImageLiveTests.agent
        ) async throws -> BuildID {
            try await service.startSession(
                try StartImageSessionRequest(
                    projectRoot: root.path, agentId: agent, mode: mode, sourceId: source)
            ).sessionId
        }

        func waitFor(_ id: BuildID, _ wanted: ImageSessionState) async -> Bool {
            for _ in 0..<20_000 {
                let status = try? await service.sessionStatus(id)
                if status?.state == wanted { return true }
                if let status, status.state == .failed {
                    Issue.record("The session failed: \(status.message ?? "")")
                    return false
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        func building() -> [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: folder.buildingImages.path))
                ?? []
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

    /// A session gets the real project copy in its VM's share, made through its build folder.
    /// Negative: a second session is refused while one is open. Daemon stop (`endAll`) ends the
    /// open session: its VM stops, and no build folder and no share stay.
    @Test func aSessionCopiesTheProjectAndDaemonStopLeavesNoFolder() async throws {
        let h = try await Harness()
        let id = try await h.start(h.rootA)
        #expect(await h.waitFor(id, .ready))
        let vm = try #require(h.host.inner.vms.first)
        let share = try h.folder.shareFolder(vm.vmID)
        let copied = try? String(
            contentsOf: share.appendingPathComponent("workspace/README.md"), encoding: .utf8)
        let copyFolder = h.folder.buildFolder(id).appendingPathComponent(SessionCopy.folderName)
        let copyLeft = FileManager.default.fileExists(atPath: copyFolder.path)
        let runsLeft =
            (try? FileManager.default.contentsOfDirectory(atPath: h.folder.runs.path)) ?? []

        var second: AviaryError?
        do {
            _ = try await h.start(h.rootB)
        } catch {
            second = error as? AviaryError
        }

        await h.service.endAll()
        let state = try await h.service.sessionStatus(id).state
        let buildLeft = h.building()
        let shareLeft = FileManager.default.fileExists(atPath: share.path)
        let vmCount = h.host.inner.vms.count
        await h.remove()

        #expect(copied == "hello\n")
        #expect(!copyLeft)
        #expect(runsLeft.isEmpty)
        #expect(second?.code == .conflict)
        #expect(vmCount == 1)
        #expect(state == .failed)
        #expect(vm.stopped)
        #expect(buildLeft.isEmpty)
        #expect(!shareLeft)
    }

    /// Create stores the image for the session's own project; nothing names another project.
    @Test func createSavesForTheSessionsProjectOnly() async throws {
        let h = try await Harness()
        let id = try await h.start(h.rootA)
        #expect(await h.waitFor(id, .ready))
        let reply = try await h.service.create(CreateCustomImageRequest(sessionId: id))
        let inA = try await h.service.list(projectRoot: h.rootA.path, agentId: Self.agent)
        let inB = try await h.service.list(projectRoot: h.rootB.path, agentId: Self.agent)
        let buildLeft = h.building()
        await h.remove()
        #expect(reply.imageId != nil)
        #expect(inA.map(\.id) == [reply.imageId].compactMap { $0 })
        #expect(inA.first?.projectId == h.projectA.id)
        #expect(inA.first?.projectPath == h.projectA.path)
        #expect(inB.isEmpty)
        #expect(buildLeft.isEmpty)
    }

    /// Negative: an Edit from project A of project B's golden image is refused before any VM.
    @Test func anEditOfAnotherProjectsImageIsRefused() async throws {
        let h = try await Harness()
        let first = try await h.start(h.rootB)
        #expect(await h.waitFor(first, .ready))
        let made = try await h.service.create(CreateCustomImageRequest(sessionId: first))
        let imageB = try #require(made.imageId)
        let before = h.host.inner.vms.count
        var refusal: AviaryError?
        do {
            _ = try await h.start(h.rootA, mode: .edit, source: imageB)
        } catch {
            refusal = error as? AviaryError
        }
        let after = h.host.inner.vms.count
        let buildLeft = h.building()
        await h.remove()
        #expect(refusal?.code == .invalidState)
        #expect(after == before)
        #expect(buildLeft.isEmpty)
    }

    /// Negative: an unknown agent, an unregistered folder and a folder inside a project are
    /// refused before any session or choice.
    @Test func unknownAgentsAndFoldersAreRefused() async throws {
        let h = try await Harness()
        let inside = h.rootA.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let stray = h.home.appendingPathComponent("stray", isDirectory: true)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        var codes: [AviaryError.Code?] = []
        for attempt in [(h.rootA, "nobody"), (stray, Self.agent), (inside, Self.agent)] {
            do {
                _ = try await h.start(attempt.0, agent: attempt.1)
                codes.append(nil)
            } catch {
                codes.append((error as? AviaryError)?.code)
            }
        }
        var choiceRefused = false
        do {
            try await h.service.setChoice(
                try SetCustomImageChoiceRequest(
                    projectRoot: stray.path, agentId: Self.agent, choice: .none))
        } catch {
            choiceRefused = true
        }
        let vmCount = h.host.inner.vms.count
        await h.remove()
        #expect(!codes.contains { $0 == nil })
        #expect(choiceRefused)
        #expect(vmCount == 0)
    }

    @Test func theChoiceIsStoredForTheProjectAndAgent() async throws {
        let h = try await Harness()
        try await h.service.setChoice(
            try SetCustomImageChoiceRequest(
                projectRoot: h.rootA.path, agentId: Self.agent,
                choice: .tag(try CustomImageTag.parse("front"))))
        let stored = try await h.database.read { db in
            try db.customImageChoice(projectId: "p-aaa111", agentId: GoldenImageLiveTests.agent)
        }
        await h.remove()
        #expect(stored == .tag("front"))
    }
}

/// Holds the fake host so the harness can reach it with its private type.
final class LiveFakeSessionHostBox: @unchecked Sendable {
    fileprivate let inner: LiveFakeSessionHost
    fileprivate init(_ inner: LiveFakeSessionHost) { self.inner = inner }
}
