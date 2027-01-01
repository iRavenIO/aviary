import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import GRDB
import Synchronization
import Testing
import Virtualization

@testable import AviaryImages

// Tests of the base image build: a fake image builder, the fake build VM host of
// the driver tests, and the real helper runner over small shell scripts.

// MARK: Fake image builder

/// An image builder that writes small files instead of running `avx-imagebuilder`.
final class FakeImageBuilder: ImageBuilderTool {
    struct State {
        var calls: [String] = []
        var refuse = false
        var failAt: String?
        var fetchFolders: [URL] = []
        var converts: [ConvertRequest] = []
        var seeds: [SeedRequest] = []
        var conversions = 0
        var onFetch: (@Sendable () -> Void)?
    }

    static let imageName = "noble-server-cloudimg-arm64.img"
    static let imageSHA256 = String(repeating: "d", count: 64)
    /// The size of the fake RAW file, the same as the disk size the tests ask for.
    static let rawBytes: UInt64 = 1 << 20

    private let state = Mutex(State())

    var calls: [String] { state.withLock { $0.calls } }
    var fetchFolders: [URL] { state.withLock { $0.fetchFolders } }
    var converts: [ConvertRequest] { state.withLock { $0.converts } }
    var seeds: [SeedRequest] { state.withLock { $0.seeds } }

    func set(failAt step: String?) { state.withLock { $0.failAt = step } }
    static let refusal = "The image builder's sandbox profile is missing."
    func set(refuse: Bool) { state.withLock { $0.refuse = refuse } }
    func set(onFetch: @escaping @Sendable () -> Void) { state.withLock { $0.onFetch = onFetch } }

    func checkCanStart() throws(AviaryError) {
        let refuse = state.withLock { state -> Bool in
            state.calls.append("checkCanStart")
            return state.refuse
        }
        if refuse { throw AviaryError(.notFound, message: Self.refusal) }
    }

    private func line(_ text: String) -> HelperLogLine {
        HelperLogLine(
            helper: HelperImageBuilder.helperName, pid: 4242, text: text, isJSONObject: true,
            truncated: false)
    }

    private func failure(_ step: String, log: ImageBuilderLog) throws(AviaryError) {
        guard state.withLock({ $0.failAt }) == step else { return }
        log(line(#"{"level":"ERROR","msg":"\#(step).failed","error":"checksum mismatch"}"#))
        throw AviaryError(
            .imageBuildFailed,
            message: "The image builder's \(step) failed (exit code 1): \(step).failed: "
                + "checksum mismatch")
    }

    func fetch(into folder: URL, log: @escaping ImageBuilderLog) async throws(AviaryError)
        -> OSImageDownload
    {
        let onFetch = state.withLock { state in
            state.calls.append("fetch")
            state.fetchFolders.append(folder)
            return state.onFetch
        }
        onFetch?()
        log(line(#"{"level":"INFO","msg":"fetch.start"}"#))
        try failure("fetch", log: log)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent(Self.imageName)
        FileManager.default.createFile(atPath: image.path, contents: Data("qcow2".utf8))
        return OSImageDownload(
            release: "20261101", image: Self.imageName, imagePath: image.path,
            sha256: Self.imageSHA256, bytes: 5)
    }

    func convert(_ request: ConvertRequest, log: @escaping ImageBuilderLog)
        async throws(AviaryError)
    {
        let number = state.withLock { state -> Int in
            state.calls.append("convert")
            state.converts.append(request)
            state.conversions += 1
            return state.conversions
        }
        try failure("convert", log: log)
        // Each conversion differs, so every base version gets its own digest.
        var bytes = Data(repeating: UInt8(number), count: 64 * 1024)
        bytes.append(Data(count: Int(request.sizeBytes) - bytes.count))
        do {
            try bytes.write(to: request.output)
        } catch {
            throw AviaryError(.internal, message: "The fake convert failed: \(error)")
        }
    }

    func seed(_ request: SeedRequest, log: @escaping ImageBuilderLog) async throws(AviaryError) {
        state.withLock {
            $0.calls.append("seed")
            $0.seeds.append(request)
        }
        try failure("seed", log: log)
        FileManager.default.createFile(
            atPath: request.output.path, contents: Data(count: 1 << 20))
    }
}

// MARK: Hosts

/// A host that builds each build VM's configuration the way the VM manager does, to read what
/// the framework would get, and then hands the request to the fake host.
final class ConfigCheckingHost: BuildVMHost {
    struct Seen: Sendable, Equatable {
        var role: LinuxVMRole
        var seed: URL?
        var seedReadOnly: Bool?
        var blockDevices: Int
    }

    let inner: FakeBuildHost
    let scratch: URL
    private let seen = Mutex<[Seen]>([])

    init(inner: FakeBuildHost, scratch: URL) {
        self.inner = inner
        self.scratch = scratch
    }

    var all: [Seen] { seen.withLock { $0 } }

    func startBuildVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any BuildVMSession
    {
        let pipe = Pipe()
        let pair = try NetworkSocketPair()
        let configuration = try LinuxConfig(
            rosettaAvailability: { .installed }, validator: { _ in }
        )
        .make(
            LinuxVMRequest(
                role: request.role, cpuCount: request.cpuCount,
                memorySize: request.memorySize, rootDisk: request.sourceDisk,
                efiVariableStore: scratch.appendingPathComponent(UUID().uuidString),
                seedDisk: request.seedDisk, rosetta: request.rosetta,
                consoleOutput: pipe.fileHandleForWriting, network: try pair.vmFileHandle()))
        let devices = configuration.configuration.storageDevices
        var seed: VZDiskImageStorageDeviceAttachment?
        if devices.count > 1 {
            seed =
                (devices.last as? VZVirtioBlockDeviceConfiguration)?.attachment
                as? VZDiskImageStorageDeviceAttachment
        }
        seen.withLock {
            $0.append(
                Seen(
                    role: request.role, seed: seed?.url.standardizedFileURL,
                    seedReadOnly: seed?.isReadOnly, blockDevices: devices.count))
        }
        // The fake host copies the disk with its flags, while the VM manager clones it and
        // clears the seal (DiskOps.clone). A sealed source is cloned here first, so the fake
        // gets a plain file as the manager's clone would be.
        var forward = request
        if isImmutable(request.sourceDisk) {
            let clone = scratch.appendingPathComponent("source-\(UUID().uuidString).raw")
            try DiskOps.clone(from: request.sourceDisk, to: clone)
            forward.sourceDisk = clone
        }
        return try await inner.startBuildVM(forward, sinks: sinks)
    }
}

/// A build VM whose seed failed: its console shows the failure and it powers off before the
/// guest says hello.
final class StoppedBeforeHelloSession: BuildVMSession {
    let vmID = VMID(number: 7)!
    let disk: URL
    let inbound: AsyncStream<GuestControlMessage>

    init(disk: URL) {
        self.disk = disk
        let (stream, continuation) = AsyncStream.makeStream(of: GuestControlMessage.self)
        continuation.finish()
        inbound = stream
    }

    func waitForHello() async throws(AviaryError) -> GuestHello {
        throw AviaryError(.invalidState, message: "The VM stopped before the guest said hello.")
    }

    func send(_ message: HostControlMessage) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "The VM has stopped.")
    }

    func powerOff() async -> BuildVMStop { .forced }

    func stop() async -> String? { nil }
}

final class StoppedBeforeHelloHost: BuildVMHost {
    let folder: DataFolder

    init(folder: DataFolder) { self.folder = folder }

    func startBuildVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any BuildVMSession
    {
        sinks.console(ConsoleLine(time: 1_800_000_000_000_000, text: "aviary-base: packages"))
        sinks.console(
            ConsoleLine(
                time: 1_800_000_000_000_001,
                text: "aviary-base: failed at line 42 with exit code 100"))
        let disk = folder.buildFolder(request.buildId!).appendingPathComponent(
            VMManager.diskFileName)
        return StoppedBeforeHelloSession(disk: disk)
    }
}

// MARK: Harness

/// A data folder with no base image yet, a fake bundle and a base image builder.
final class BaseHarness: Sendable {
    static let agent = BuildHarness.agent
    static let line = ImageLine.base(
        baseDefinition: "ubuntu-24.04", agentId: "claude-code", guest: .linux)

    let home: URL
    let folder: DataFolder
    let database: AviaryDatabase
    let clock = TestClock()
    let wall = TestWallClock()
    let free = TestFreeSpace(50 * gib)
    let notes = NoteLog()
    let fakeHost: FakeBuildHost
    let checkingHost: ConfigCheckingHost
    let driver: BuildDriver
    let tool = FakeImageBuilder()
    let resources: BaseImageResources
    let guest: GuestBinary
    let builder: BaseImageBuilder
    let helperLines = LineSink()

    init(host: ((DataFolder) -> any BuildVMHost)? = nil) async throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-base-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        folder = try DataFolder.open(home: home)
        database = try AviaryDatabase(folder: folder)
        fakeHost = FakeBuildHost(folder: folder, clock: clock)
        let scratch = home.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        checkingHost = ConfigCheckingHost(inner: fakeHost, scratch: scratch)
        driver = BuildHarness.makeDriver(
            folder: folder, database: database, host: host?(folder) ?? checkingHost,
            clock: clock, wall: wall, free: free, notes: notes)
        resources = try Self.makeBundle(in: home)
        guest = try GuestBinary.read(at: resources.guestBinary, appVersion: "0.1.0")
        builder = BaseImageBuilder(
            driver: driver, tool: tool, resources: resources, guest: guest,
            helperLog: helperLines.function)
    }

    /// A fake `Contents` folder with the files a base build reads.
    static func makeBundle(in home: URL) throws -> BaseImageResources {
        let contents = home.appendingPathComponent("Aviary.app/Contents", isDirectory: true)
        let resources = BaseImageResources(bundleContents: contents)
        let manager = FileManager.default
        for folder in [
            resources.guestBinary.deletingLastPathComponent(), resources.cloudInitTemplates,
            resources.agents, resources.imageBuilder.deletingLastPathComponent(),
        ] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("fake guest binary".utf8).write(to: resources.guestBinary)
        try Data("[Service]\nExecStart=/usr/local/libexec/aviary-guest\n".utf8)
            .write(to: resources.guestUnit)
        try Data("#cloud-config\n".utf8).write(
            to: resources.cloudInitTemplates.appendingPathComponent("base-user-data.tmpl"))
        try Data("instance-id: {{.InstanceID}}\n".utf8).write(
            to: resources.cloudInitTemplates.appendingPathComponent("meta-data.tmpl"))
        try writePins(resources)
        return resources
    }

    /// The pins file of the image builder, with one checksum per part.
    static func writePins(
        _ resources: BaseImageResources, node: String = "n1", claude: String = "c1",
        codex: String = "x1"
    ) throws {
        let text = """
            {"agents":{"claude-code":{"BinarySHA256":"\(claude)"},"codex":{"SHA256":"\(codex)"}},\
            "shared":{"node":{"SHA256":"\(node)"}}}
            """
        try Data(text.utf8).write(
            to: resources.cloudInitTemplates.appendingPathComponent(BaseImageBuilder.pinsFileName))
    }

    func request(agent: AgentDefinition = BaseHarness.agent) -> BaseBuildRequest {
        BaseBuildRequest(agent: agent, diskBytes: FakeImageBuilder.rawBytes)
    }

    func bases() async throws -> [Image] {
        try await database.read { db in try db.images(in: Self.line) }
    }

    func builds() async throws -> [ImageBuild] {
        try await database.read { db in try ImageBuild.fetchAll(db) }
    }

    func children(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    func logText(_ hash: String?) throws -> String {
        guard let hash else { return "" }
        return String(decoding: try BlobStore(folder: folder).get(hash: hash), as: UTF8.self)
    }

    /// Nothing of a base build is left on disk: no version, no build folder, no staging.
    func expectNothingLeft(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(children(folder.baseImages).isEmpty, sourceLocation: sourceLocation)
        #expect(children(folder.buildingImages).isEmpty, sourceLocation: sourceLocation)
        #expect(children(builder.stagingRoot).isEmpty, sourceLocation: sourceLocation)
    }

    func remove() async {
        try? await database.close()
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? [] {
            chflags(home.appendingPathComponent(path).path, 0)
            chmod(home.appendingPathComponent(path).path, 0o700)
        }
        chflags(home.path, 0)
        try? FileManager.default.removeItem(at: home)
    }
}

/// A Golden Image request on the base of the harness, with an image section.
private func goldenRequest() throws -> GoldenBuildRequest {
    GoldenBuildRequest(
        projectId: "demo", agent: BaseHarness.agent, projectPath: BuildHarness.projectPath,
        image: try BuildHarness.image(), configSchema: 1,
        configHash: String(repeating: "a", count: 64))
}

// MARK: Base build

@Suite(.timeLimit(.minutes(5))) struct BaseImageTests {
    @Test func theStepsRunInOrderAndTheBaseBecomesCurrent() async throws {
        let h = try await BaseHarness()
        let outcome = try await h.builder.build(h.request())
        let report = outcome.report
        #expect(report.outcome == .built)
        let base = try #require(report.image)

        // Steps 1 to 3 through the image builder, in order.
        #expect(h.tool.calls == ["checkCanStart", "fetch", "convert", "seed"])
        #expect(
            h.tool.fetchFolders
                == [h.folder.downloads.appendingPathComponent("ubuntu-24.04-arm64")])
        let convert = try #require(h.tool.converts.first)
        #expect(convert.source.lastPathComponent == FakeImageBuilder.imageName)
        #expect(
            convert.output.deletingLastPathComponent() == h.builder.stagingFolder(report.buildId))
        #expect(convert.sizeBytes == FakeImageBuilder.rawBytes)
        let seed = try #require(h.tool.seeds.first)
        #expect(seed.templates == h.resources.cloudInitTemplates)
        #expect(seed.guestBinary == h.resources.guestBinary)
        #expect(seed.guestUnit == h.resources.guestUnit)
        #expect(seed.imageId.rawValue == base.id)
        #expect(seed.instanceId == report.buildId)
        #expect(seed.agentVersion == "2.1.3")

        // The build VM boots the converted disk with the seed.
        let session = try #require(h.fakeHost.last)
        #expect(session.request.role == .baseBuild)
        #expect(session.request.sourceDisk == convert.output)
        #expect(session.request.seedDisk == seed.output)
        #expect(session.request.diskSize == FakeImageBuilder.rawBytes)
        #expect(!session.request.rosetta)

        // Then the host's half: verify, manifest, clean, poweroff.
        let kinds = session.sent.map(\.typeName)
        #expect(
            kinds == [
                "configureBuild", "provisionStep", "provisionStep", "provisionStep",
                "provisionStep", "collectManifest", "cleanImage", "poweroff",
            ])
        // The two HTTPS installs run after configureBuild gave the guest the build CA.
        #expect(
            session.stepNames == [
                BuildJob.nodeInstallStepName, BuildJob.browserInstallStepName,
                BuildJob.agentInstallStepName, BuildJob.agentVerifyStepName,
            ])
        var scripts: [String] = []
        for message in session.sent {
            if case .provisionStep(let step) = message { scripts.append(step.script) }
        }
        #expect(scripts.first == BuildJob.nodeInstallScript)
        #expect(scripts.last == "claude --version")
        #expect(scripts[1] == BuildJob.browserInstallScript)
        #expect(scripts.count == 4 && !scripts[2].contains("${version}"))
        for message in session.sent {
            if case .cleanImage(let clean) = message { #expect(clean.projectPath == "") }
        }

        // The version: Ready, current, sealed in images/base/<id>/, recorded per base
        // definition and agent.
        #expect(base.kind == .base)
        #expect(base.baseDefinition == "ubuntu-24.04")
        #expect(base.agentId == "claude-code")
        #expect(base.current)
        #expect(base.state == .ready)
        #expect(base.version == 1)
        #expect(base.path == "images/base/\(base.id)")
        #expect(base.baseImageId == nil)
        let stored = try await h.bases()
        #expect(stored.map(\.id) == [base.id])
        let versionFolder = h.folder.baseImageFolder(try #require(BaseImageID(rawValue: base.id)))
        #expect(h.children(versionFolder) == ["disk.raw", "manifest.json"])
        #expect(isImmutable(versionFolder))
        let manifest = try ImageManifest.read(fromFolder: versionFolder)
        #expect(manifest.agentVersion == "2.1.3")
        #expect(manifest.base == nil)
        #expect(manifest.guestVersion == h.guest.version)
        let key = try h.builder.baseImageKey(
            h.request(),
            download: OSImageDownload(
                release: "20261101", image: FakeImageBuilder.imageName, imagePath: "/x",
                sha256: FakeImageBuilder.imageSHA256, bytes: 5))
        #expect(base.imageKey == key)
        #expect(manifest.imageKey == key)
        #expect(manifest.recipeDigest == (try h.builder.recipeDigest(h.request())))

        // The build ended, and nothing of the preparation is left.
        let builds = try await h.builds()
        #expect(builds.map(\.state) == [.succeeded])
        #expect(builds.first?.kind == .base)
        #expect(builds.first?.baseDefinition == "ubuntu-24.04")
        #expect(h.children(h.builder.stagingRoot).isEmpty)
        #expect(h.children(h.folder.buildingImages).isEmpty)

        // Duration and real disk use against the targets.
        #expect(outcome.diskBytes == base.sizeBytes)
        #expect(outcome.diskBytes != nil)
        #expect(outcome.meetsDiskTarget)
        #expect(outcome.meetsDurationTarget)
        #expect(outcome.durationMs >= 0)
        #expect(!h.helperLines.all.isEmpty, "the helper's lines reach the sink")
        await h.remove()
    }

    @Test func aMissedTargetIsNoted() async throws {
        let h = try await BaseHarness()
        // The download takes 11 minutes on the test's wall clock.
        let wall = h.wall
        h.tool.set(onFetch: { wall.advance(byMicroseconds: 11 * 60 * 1_000_000) })
        let outcome = try await h.builder.build(h.request())
        #expect(outcome.report.outcome == .built)
        #expect(!outcome.meetsDurationTarget)
        #expect(h.notes.all.contains { $0.contains("over the target of 600 s") })
        await h.remove()
    }

    // MARK: Failures

    @Test(arguments: ["fetch", "convert", "seed"])
    func aFailedPreparationLeavesNoBaseAndNoFolder(step: String) async throws {
        let h = try await BaseHarness()
        h.tool.set(failAt: step)
        let outcome = try await h.builder.build(h.request())
        let report = outcome.report
        #expect(report.outcome == .failed)
        #expect(report.failedStep == step)
        #expect(report.message?.contains("checksum mismatch") == true)
        #expect(h.fakeHost.sessions.isEmpty, "no build VM starts")
        #expect(try await h.bases().isEmpty)
        h.expectNothingLeft()

        let builds = try await h.builds()
        #expect(builds.count == 1)
        let build = try #require(builds.first)
        #expect(build.state == .failed)
        #expect(build.failedStep == step)
        #expect(build.kind == .base)
        #expect(build.agentId == "claude-code")
        #expect(build.imageId == nil)
        let log = try h.logText(build.logBlob)
        #expect(log.contains("avx-imagebuilder: "))
        #expect(log.contains("checksum mismatch"))
        #expect(log.contains("The build failed at step \"\(step)\""))

        // The base shows Build failed, so the failure is visible.
        let status = ImageStatusReport.evaluate(
            versions: [], builds: builds, currentKey: String(repeating: "e", count: 64),
            maxAgeDays: 14, now: h.wall.now, vms: [])
        #expect(status.status == .buildFailed)
        await h.remove()
    }

    @Test func aFailedVerifyLeavesNoBaseAndNoFolder() async throws {
        let h = try await BaseHarness()
        var script = GuestScript()
        script.exitCodes = [BuildJob.agentVerifyStepName: 1]
        h.fakeHost.set(script)
        let outcome = try await h.builder.build(h.request())
        #expect(outcome.report.outcome == .failed)
        #expect(outcome.report.failedStep == BuildJob.agentVerifyStepName)
        #expect(outcome.diskBytes == nil)
        #expect(!outcome.meetsDiskTarget)
        #expect(try await h.bases().isEmpty)
        h.expectNothingLeft()
        let build = try #require(try await h.builds().first)
        #expect(build.state == .failed)
        #expect(build.failedStep == BuildJob.agentVerifyStepName)
        await h.remove()
    }

    @Test func aVMThatStopsBeforeHelloFailsTheBuild() async throws {
        let h = try await BaseHarness(host: { StoppedBeforeHelloHost(folder: $0) })
        let outcome = try await h.builder.build(h.request())
        #expect(outcome.report.outcome == .failed)
        #expect(outcome.report.failedStep == "hello")
        let log = try h.logText(outcome.report.logBlob)
        #expect(log.contains("aviary-base: failed at line 42 with exit code 100"))
        #expect(try await h.bases().isEmpty)
        h.expectNothingLeft()
        await h.remove()
    }

    // MARK: Seed

    @Test func theSeedIsAttachedReadOnlyAndOnlyToBaseBuilds() async throws {
        let h = try await BaseHarness()
        let outcome = try await h.builder.build(h.request())
        #expect(outcome.report.outcome == .built)
        let golden = try await GoldenImageBuilder(driver: h.driver, guest: h.guest)
            .build(try goldenRequest())
        guard case .built(let report) = golden else {
            Issue.record("Expected a Golden Image build, got \(golden)")
            return
        }
        #expect(report.outcome == .built)

        let seen = h.checkingHost.all
        #expect(seen.map(\.role) == [.baseBuild, .goldenBuild])
        let base = try #require(seen.first)
        let seed = try #require(h.tool.seeds.first)
        #expect(base.seed == seed.output.standardizedFileURL)
        #expect(base.seedReadOnly == true)
        #expect(base.blockDevices == 2)
        #expect(seen.last?.seed == nil)
        #expect(seen.last?.blockDevices == 1)
        #expect(h.fakeHost.sessions.last?.request.seedDisk == nil)
        await h.remove()
    }

    // MARK: Versions and retention

    @Test func aSecondBaseVersionMakesTheGoldenImagesOnTheFirstOutdated() async throws {
        let h = try await BaseHarness()
        let first = try #require(try await h.builder.build(h.request()).report.image)
        let golden = try await GoldenImageBuilder(driver: h.driver, guest: h.guest)
            .build(try goldenRequest())
        guard case .built(let goldenReport) = golden, let goldenImage = goldenReport.image else {
            Issue.record("Expected a Golden Image build, got \(golden)")
            return
        }
        #expect(goldenImage.baseImageId == first.id)

        func goldenStatus() async throws -> ImageStatusReport {
            let base = try #require(
                try await h.database.read { db in try db.currentImage(in: BaseHarness.line) })
            let key = try ImageKey.compute(
                ImageKey.Inputs(
                    image: try BuildHarness.image(),
                    baseImageDigest: try #require(ImageStore.plainDigest(base.digest)),
                    guestBinarySHA256: h.guest.sha256))
            let line = BuildHarness.line
            let (versions, builds) = try await h.database.read { db in
                (try db.images(in: line), try db.imageBuilds(in: line))
            }
            return ImageStatusReport.evaluate(
                versions: versions, builds: builds, currentKey: key, maxAgeDays: 14,
                now: h.wall.now, vms: [])
        }
        #expect(try await goldenStatus().status == .ready)

        let second = try await h.builder.build(h.request())
        let secondBase = try #require(second.report.image)
        #expect(secondBase.version == 2)
        #expect(secondBase.current)
        #expect(secondBase.digest != first.digest)
        // The first base stays: the current Golden Image still uses it.
        #expect(second.deletedVersions.isEmpty)
        let bases = try await h.bases()
        #expect(bases.map(\.id).sorted() == [first.id, secondBase.id].sorted())
        #expect(bases.first { $0.id == first.id }?.current == false)

        let status = try await goldenStatus()
        #expect(status.status == .outdated)
        #expect(status.outdatedReasons == [.keyChanged])
        await h.remove()
    }

    @Test func baseRetentionDeletesAnOldVersionNothingUses() async throws {
        let h = try await BaseHarness()
        let first = try #require(try await h.builder.build(h.request()).report.image)
        let firstFolder = h.folder.baseImageFolder(try #require(BaseImageID(rawValue: first.id)))
        #expect(FileManager.default.fileExists(atPath: firstFolder.path))

        let second = try await h.builder.build(h.request())
        let secondBase = try #require(second.report.image)
        #expect(second.deletedVersions == [first.id])
        #expect(try await h.bases().map(\.id) == [secondBase.id])
        #expect(!FileManager.default.fileExists(atPath: firstFolder.path))
        await h.remove()
    }

    @Test func aVersionARunningVMUsesIsKept() async throws {
        let h = try await BaseHarness()
        let first = try #require(try await h.builder.build(h.request()).report.image)
        let vm = VM(
            id: VMID(number: 90)!, kind: .run,
            imageId: .base(try #require(BaseImageID(rawValue: first.id))),
            guest: .linux, state: .running, createdAt: h.wall.now)
        try await h.database.write { db in try vm.insert(db) }
        let second = try await h.builder.build(h.request())
        #expect(second.report.outcome == .built)
        #expect(second.deletedVersions.isEmpty)
        #expect(try await h.bases().count == 2)
        await h.remove()
    }

    // MARK: Refusals

    @Test func anUnpinnedAgentRefusesToStart() async throws {
        let h = try await BaseHarness()
        let unpinned = AgentDefinition(
            id: "claude-code", name: "Claude Code", command: "claude",
            install: .init(
                script: "/usr/local/libexec/aviary-install-claude-code ${version}",
                version: AgentDefinition.Install.unpinnedVersion, verify: "claude --version"))
        await #expect {
            _ = try await h.builder.build(h.request(agent: unpinned))
        } throws: { error in
            let error = error as? AviaryError
            return error?.code == .imageBuildFailed
                && error?.message.contains("Claude Code cannot be built") == true
                && error?.message.contains("not pinned") == true
        }
        #expect(h.tool.calls.isEmpty, "nothing starts")
        #expect(try await h.builds().isEmpty, "nothing is recorded")
        h.expectNothingLeft()
        await h.remove()
    }

    /// The bundled definition and the image builder must name the same Claude Code version:
    /// the image builder refuses a build whose agent version differs from its pin.
    @Test func theBundledDefinitionIsPinnedToTheImageBuildersVersion() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let agent = try AgentDefinition.load(
            contentsOf: root.appendingPathComponent("apps/Aviary/Resources/agents/claude-code.json")
        )
        #expect(agent.install.isPinned)
        #expect(try agent.install.resolvedScript().hasSuffix(" " + agent.install.version))
        let pins = try String(
            contentsOf: root.appendingPathComponent("imagebuilder/internal/seed/pins.go"),
            encoding: .utf8)
        #expect(pins.contains("ClaudeCodeVersion = \"\(agent.install.version)\""))
    }

    @Test func anotherBaseDefinitionIsRefused() async throws {
        let h = try await BaseHarness()
        var request = h.request()
        request.baseDefinition = "debian-12"
        await #expect {
            _ = try await h.builder.build(request)
        } throws: { error in
            (error as? AviaryError)?.code == .configInvalid
        }
        #expect(h.tool.calls.isEmpty)
        await h.remove()
    }

    @Test func lowFreeSpaceRefusesBeforeTheDownload() async throws {
        let h = try await BaseHarness()
        h.free.set(12 * gib)
        await #expect {
            _ = try await h.builder.build(h.request())
        } throws: { error in
            (error as? AviaryError)?.message.contains("13") == true
        }
        #expect(!h.tool.calls.contains("fetch"))
        #expect(try await h.builds().isEmpty)
        await h.remove()
    }

    /// Security: without its sandbox profile the image builder never starts, and
    /// there is no switch that starts it bare.
    @Test func aMissingSandboxProfileRefusesToStartTheImageBuilder() async throws {
        let h = try await BaseHarness()
        let scripts = try ScriptFolder()
        let marker = scripts.url.appendingPathComponent("ran")
        let helper = try scripts.script("helper", "printf ran > '\(marker.path)'\nexit 0")
        let bare = HelperImageBuilder(
            executable: helper,
            sandboxProfile: scripts.url.appendingPathComponent("missing/imagebuilder.sb"),
            inputs: scripts.url)
        let isRefusal: @Sendable (any Error) -> Bool = { error in
            let error = error as? AviaryError
            return error?.code == .notFound
                && error?.message.contains("sandbox profile is missing") == true
        }

        #expect(performing: { try bare.checkCanStart() }, throws: isRefusal)
        await #expect(
            performing: { _ = try await bare.fetch(into: scripts.url, log: { _ in }) },
            throws: isRefusal)

        let builder = BaseImageBuilder(
            driver: h.driver, tool: bare, resources: h.resources, guest: h.guest)
        await #expect(performing: { _ = try await builder.build(h.request()) }, throws: isRefusal)
        #expect(!FileManager.default.fileExists(atPath: marker.path), "the helper never ran")
        #expect(try await h.builds().isEmpty)
        h.expectNothingLeft()
        await h.remove()
    }

    @Test func aChangedGuestBinaryRefuses() async throws {
        let h = try await BaseHarness()
        try Data("another guest".utf8).write(to: h.resources.guestBinary)
        await #expect(throws: AviaryError.self) { _ = try await h.builder.build(h.request()) }
        #expect(!h.tool.calls.contains("fetch"))
        await h.remove()
    }

    @Test func aStagingFolderLeftByADeadDaemonIsSwept() async throws {
        let h = try await BaseHarness()
        let left = h.builder.stagingFolder(BuildID(generator: ULIDGenerator()))
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        let foreign = h.builder.stagingRoot.appendingPathComponent("not-a-build")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        #expect(await h.builder.sweepStaging() == [left.lastPathComponent])
        #expect(h.children(h.builder.stagingRoot) == ["not-a-build"])
        await h.remove()
    }

    @Test func theBundlePathsAreTheOnesOfTheApp() {
        let contents = URL(fileURLWithPath: "/Applications/Aviary.app/Contents")
        let resources = BaseImageResources(bundleContents: contents)
        #expect(
            resources.imageBuilder.path
                == "/Applications/Aviary.app/Contents/Helpers/avx-imagebuilder")
        #expect(
            resources.guestBinary.path
                == "/Applications/Aviary.app/Contents/Resources/guest/aviary-guest-linux-arm64")
        #expect(
            resources.guestUnit.path
                == "/Applications/Aviary.app/Contents/Resources/guest/aviary-guest.service")
        #expect(
            resources.cloudInitTemplates.path
                == "/Applications/Aviary.app/Contents/Resources/cloud-init")
        #expect(resources.agents.path == "/Applications/Aviary.app/Contents/Resources/agents")
    }
}

// MARK: Real helper runner

/// A temporary folder of shell scripts that stand in for `avx-imagebuilder`. The helper starts
/// with an empty environment, so the scripts use shell built-ins and absolute paths only.
final class ScriptFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func script(_ name: String, _ body: String) throws -> URL {
        let file = url.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
        chmod(file.path, 0o755)
        return file
    }

    /// The arguments the script wrote, one per line.
    func arguments(_ name: String = "args") throws -> [String] {
        let text = try String(contentsOf: url.appendingPathComponent(name), encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(
            String.init)
    }
}

/// Collects log lines.
final class LineSink: Sendable {
    private let lines = Mutex<[HelperLogLine]>([])
    var all: [HelperLogLine] { lines.withLock { $0 } }
    var function: ImageBuilderLog { { line in self.lines.withLock { $0.append(line) } } }
}

extension BaseImageTests {
    @Suite(.timeLimit(.minutes(5))) struct HelperRunnerTests {
        static let sha = String(repeating: "d", count: 64)

        @Test func fetchReadsTheMarkerFromDescriptorOne() async throws {
            let scripts = try ScriptFolder()
            let downloads = scripts.url.appendingPathComponent("downloads/ubuntu-24.04-arm64")
            try FileManager.default.createDirectory(
                at: downloads, withIntermediateDirectories: true)
            let args = scripts.url.appendingPathComponent("args").path
            let helper = try scripts.script(
                "avx-imagebuilder",
                """
                printf '%s\\n' "$@" > '\(args)'
                printf '{"time":"t","level":"INFO","msg":"fetch.start","helper":"avx-imagebuilder"}\\n' >&2
                : > "$3/noble.img"
                printf '{"baseURL":"https://cloud-images.ubuntu.com/noble/","release":"20261101","image":"noble.img","imagePath":"%s/noble.img","sha256":"\(Self.sha)","bytes":0,"verifiedAt":"2026-11-01T00:00:00Z","cached":true}\\n' "$3"
                """)
            let sink = LineSink()
            let download = try await scripts.tool(helper)
                .fetch(into: downloads, log: sink.function)
            #expect(try scripts.arguments() == ["fetch", "-dir", downloads.path])
            #expect(download.release == "20261101")
            #expect(download.image == "noble.img")
            #expect(download.imagePath == downloads.appendingPathComponent("noble.img").path)
            #expect(download.sha256 == Self.sha)
            #expect(download.cached)
            #expect(sink.all.map(\.helper) == ["avx-imagebuilder"])
            #expect(sink.all.first?.isJSONObject == true)
            #expect(sink.all.first?.text.contains("fetch.start") == true)
        }

        @Test func aFailedFetchReportsTheHelpersError() async throws {
            let scripts = try ScriptFolder()
            let helper = try scripts.script(
                "avx-imagebuilder",
                """
                printf '{"level":"INFO","msg":"fetch.start","helper":"avx-imagebuilder"}\\n' >&2
                printf '{"level":"ERROR","msg":"fetch.failed","helper":"avx-imagebuilder","error":"checksum mismatch","verified":false}\\n' >&2
                exit 1
                """)
            await #expect {
                _ = try await scripts.tool(helper)
                    .fetch(into: scripts.url, log: { _ in })
            } throws: { error in
                let error = error as? AviaryError
                return error?.code == .imageBuildFailed
                    && error?.message.contains("exit code 1") == true
                    && error?.message.contains("fetch.failed: checksum mismatch") == true
            }
        }

        @Test func aWrongCommandLineIsAnInternalFault() async throws {
            let scripts = try ScriptFolder()
            let helper = try scripts.script("avx-imagebuilder", "printf 'usage\\n' >&2\nexit 2")
            await #expect {
                _ = try await scripts.tool(helper)
                    .fetch(into: scripts.url, log: { _ in })
            } throws: { error in
                (error as? AviaryError)?.code == .internal
            }
        }

        @Test func aMarkerOutsideTheFolderIsRefused() async throws {
            let scripts = try ScriptFolder()
            let helper = try scripts.script(
                "avx-imagebuilder",
                """
                : > '\(scripts.url.path)/elsewhere.img'
                printf '{"release":"20261101","image":"elsewhere.img","imagePath":"\(scripts.url.path)/elsewhere.img","sha256":"\(Self.sha)","bytes":0}\\n'
                """)
            let downloads = scripts.url.appendingPathComponent("downloads")
            try FileManager.default.createDirectory(
                at: downloads, withIntermediateDirectories: true)
            await #expect {
                _ = try await scripts.tool(helper)
                    .fetch(into: downloads, log: { _ in })
            } throws: { error in
                (error as? AviaryError)?.message.contains("is not in") == true
            }
        }

        /// A helper that writes the file after `-out`, prints its path and keeps its arguments.
        private func outputHelper(_ scripts: ScriptFolder) throws -> URL {
            let args = scripts.url.appendingPathComponent("args").path
            return try scripts.script(
                "avx-imagebuilder",
                """
                printf '%s\\n' "$@" > '\(args)'
                out=""
                prev=""
                for a in "$@"; do
                  if [ "$prev" = "-out" ]; then out="$a"; fi
                  prev="$a"
                done
                : > "$out"
                printf '{"path":"%s"}\\n' "$out"
                """)
        }

        @Test func convertUsesThePlannedCommandLine() async throws {
            let scripts = try ScriptFolder()
            let helper = try outputHelper(scripts)
            let request = ConvertRequest(
                source: scripts.url.appendingPathComponent("noble.img"),
                output: scripts.url.appendingPathComponent("disk.raw"), sizeBytes: 107_374_182_400)
            try await scripts.tool(helper)
                .convert(request, log: { _ in })
            let expected = [
                "convert", "-in", request.source.path, "-out", request.output.path, "-size",
                "107374182400",
            ]
            #expect(try scripts.arguments() == expected)
            #expect(HelperImageBuilder.convertArguments(request) == expected)
            #expect(FileManager.default.fileExists(atPath: request.output.path))
        }

        @Test func seedUsesThePlannedCommandLine() async throws {
            let scripts = try ScriptFolder()
            let helper = try outputHelper(scripts)
            let ids = ULIDGenerator()
            let request = SeedRequest(
                templates: scripts.url.appendingPathComponent("cloud-init"),
                guestBinary: scripts.url.appendingPathComponent("aviary-guest-linux-arm64"),
                guestUnit: scripts.url.appendingPathComponent("aviary-guest.service"),
                imageId: BaseImageID(generator: ids), instanceId: BuildID(generator: ids),
                agentId: "claude-code", agentVersion: "2.1.3",
                output: scripts.url.appendingPathComponent("seed.iso"))
            for input in [request.templates, request.guestBinary, request.guestUnit] {
                try Data().write(to: input)
            }
            try await scripts.tool(helper)
                .seed(request, log: { _ in })
            let expected = [
                "seed", "-templates", request.templates.path, "-guest", request.guestBinary.path,
                "-unit", request.guestUnit.path, "-image-id", request.imageId.rawValue,
                "-instance-id", request.instanceId.rawValue, "-agent", "claude-code",
                "-agent-version", "2.1.3", "-out", request.output.path,
            ]
            #expect(try scripts.arguments() == expected)
            #expect(HelperImageBuilder.seedArguments(request) == expected)
        }

        /// The seed names the build's agent, so the image builder writes only
        /// that agent's install script and checks the version against that agent's pin.
        @Test func seedNamesTheAgentOfTheBuild() throws {
            let ids = ULIDGenerator()
            let folder = URL(fileURLWithPath: "/nonexistent")
            var request = SeedRequest(
                templates: folder, guestBinary: folder, guestUnit: folder,
                imageId: BaseImageID(generator: ids), instanceId: BuildID(generator: ids),
                agentId: "codex", agentVersion: "0.174.0", output: folder)
            let codex = HelperImageBuilder.seedArguments(request)
            let at = try #require(codex.firstIndex(of: "-agent"))
            #expect(codex[at + 1] == "codex")
            #expect(codex.filter { $0 == "-agent" }.count == 1)
            #expect(!codex.contains("claude-code"))
            request.agentId = "claude-code"
            let claude = HelperImageBuilder.seedArguments(request)
            #expect(claude[try #require(claude.firstIndex(of: "-agent")) + 1] == "claude-code")
            #expect(!claude.contains("codex"))
        }

        @Test func aResultThatNamesAnotherFileIsRefused() async throws {
            let scripts = try ScriptFolder()
            let helper = try scripts.script(
                "avx-imagebuilder", #"printf '{"path":"/elsewhere"}\n'"#)
            let request = ConvertRequest(
                source: scripts.url.appendingPathComponent("noble.img"),
                output: scripts.url.appendingPathComponent("disk.raw"), sizeBytes: 1)
            await #expect(throws: AviaryError.self) {
                try await scripts.tool(helper)
                    .convert(request, log: { _ in })
            }
        }

        @Test func aCancelStopsTheHelper() async throws {
            let scripts = try ScriptFolder()
            let helper = try scripts.script("avx-imagebuilder", "exec /bin/sleep 600")
            let started = ContinuousClock.now
            let task = Task {
                try await scripts.tool(helper)
                    .fetch(into: scripts.url, log: { _ in })
            }
            try await Task.sleep(for: .milliseconds(300))
            task.cancel()
            await #expect(throws: AviaryError.self) { _ = try await task.value }
            #expect(ContinuousClock.now - started < .seconds(120))
        }

        @Test func aMissingHelperIsReported() {
            let missing = HelperImageBuilder(
                executable: URL(fileURLWithPath: "/nonexistent/avx-imagebuilder"),
                sandboxProfile: URL(fileURLWithPath: "/nonexistent/imagebuilder.sb"),
                inputs: URL(fileURLWithPath: "/"))
            #expect {
                try missing.checkCanStart()
            } throws: { error in
                (error as? AviaryError)?.code == .notFound
            }
        }
    }
}
