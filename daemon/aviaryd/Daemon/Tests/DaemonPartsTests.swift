import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import AviaryVM
import Foundation
import GRDB
import Testing

@testable import aviaryd

/// What a child process gave.
struct ProcessResult {
    var status: Int32
    var output: String
    var error: String
}

/// Runs `executable` to its end.
func runProcess(
    _ executable: URL, _ arguments: [String], environment: [String: String] = [:]
) throws -> ProcessResult {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin"].merging(environment) { _, new in new }
    let output = Pipe()
    let error = Pipe()
    process.standardOutput = output
    process.standardError = error
    try process.run()
    let outData = output.fileHandleForReading.readDataToEndOfFile()
    let errData = error.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ProcessResult(
        status: process.terminationStatus, output: String(decoding: outData, as: UTF8.self),
        error: String(decoding: errData, as: UTF8.self))
}

/// The lock.
@Suite(.ownThreads) struct DataFolderLockTests {
    func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-lock-tests-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func twoLocksInOneProcessExcludeEachOther() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .acquired(let first) = try DataFolderLock.acquire(in: root, pid: 111) else {
            Issue.record("the first lock was not acquired")
            return
        }
        guard case .busy(let holder) = try DataFolderLock.acquire(in: root, pid: 222) else {
            Issue.record("the second lock was acquired while the first was held")
            return
        }
        #expect(holder == 111)
        first.release()
        // Another test may be starting a child process at this moment. Until that child has
        // replaced its image, it holds a copy of the lock's descriptor, so the lock can stay
        // held for an instant after the release. The acquire is tried for up to two seconds.
        var reacquired: DataFolderLock?
        for _ in 0..<100 where reacquired == nil {
            if case .acquired(let lock) = try DataFolderLock.acquire(in: root, pid: 333) {
                reacquired = lock
            } else {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        guard let second = reacquired else {
            Issue.record("the lock was not free after its release")
            return
        }
        #expect(
            try String(contentsOf: root.appendingPathComponent("aviaryd.lock"), encoding: .utf8)
                == "333\n")
        second.release()
    }

    @Test func aLinkInPlaceOfTheLockFileIsRefused() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("aviaryd.lock").path,
            withDestinationPath: root.appendingPathComponent("elsewhere").path)
        #expect(throws: AviaryError.self) { try DataFolderLock.acquire(in: root) }
    }

    /// A second aviaryd on the same temporary root exits with "already
    /// running". The first holder is this test process, through the same lock code.
    @Test func aSecondAviarydProcessSaysAlreadyRunning() throws {
        let aviaryd = try BuiltProducts.aviaryd()
        let box = try DaemonSandbox()
        defer { box.remove() }
        try FileManager.default.createDirectory(
            atPath: box.dataRoot, withIntermediateDirectories: true)
        guard
            case .acquired(let held) = try DataFolderLock.acquire(
                in: URL(fileURLWithPath: box.dataRoot))
        else {
            Issue.record("the first lock was not acquired")
            return
        }
        defer { held.release() }
        let result = try runProcess(aviaryd, box.imageBuild)
        #expect(result.status == DaemonExit.unavailable, "\(result.error)")
        #expect(result.error.contains("already running"))
        #expect(result.error.contains("(process \(getpid()))"))
        #expect(!FileManager.default.fileExists(atPath: box.dataRoot + "/aviary.sqlite"))
    }

    @Test func aviarydPrintsItsVersionAndRefusesNoCommand() throws {
        let aviaryd = try BuiltProducts.aviaryd()
        let version = try runProcess(aviaryd, ["--version"])
        #expect(version.status == 0)
        #expect(version.output == "aviaryd 0.0.0\n")
        let none = try runProcess(aviaryd, [])
        #expect(none.status == DaemonExit.usage)
        #expect(none.error.contains("usage: aviaryd image build"))
    }
}

/// `logs/aviaryd.log`.
@Suite(.ownThreads) struct DaemonLogTests {
    @Test func theLogRotatesAndKeepsItsFileCount() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-log-tests-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = DaemonLog(folder: folder, maxFileBytes: 200, fileCount: 3, now: { 0 })
        for index in 0..<40 { log.write(String(format: "line %02d", index)) }

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["aviaryd.log", "aviaryd.log.1", "aviaryd.log.2"])
        var texts: [String] = []
        for index in 0..<3 {
            let url = log.fileURL(index)
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
            #expect((size ?? 0) <= 200)
            texts.append(try String(contentsOf: url, encoding: .utf8))
        }
        #expect(texts[0].hasSuffix("line 39\n"))
        // Older files hold older lines.
        let firstLine = texts.map { $0.split(separator: "\n").first.map(String.init) ?? "" }
        #expect(firstLine[2] < firstLine[1] && firstLine[1] < firstLine[0])
        #expect(texts[0].hasPrefix("1970-01-01T00:00:00.000000Z line"))
    }
}

/// The log a foreground build writes to standard output.
@Suite(.ownThreads) struct BuildLogTailTests {
    struct Store {
        let root: URL
        let folder: DataFolder
        let database: AviaryDatabase

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-tail-tests-" + UUID().uuidString.lowercased(), isDirectory: true)
            folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            database = try AviaryDatabase(folder: folder)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
        }

        func insert(_ build: ImageBuild) async throws {
            try await database.write { db in try build.insert(db) }
        }

        func liveLog(_ id: BuildID) -> URL {
            folder.buildFolder(id).appendingPathComponent(BuildLog.fileName)
        }

        func writeLive(_ id: BuildID, _ text: String) throws {
            try FileManager.default.createDirectory(
                at: folder.buildFolder(id), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: liveLog(id))
        }
    }

    static let line = ImageLine.project(projectId: "demo", agentId: "claude-code", guest: .linux)
    static let old = BuildID(rawValue: "build_01JD8X00000000000000000001")!
    static let new = BuildID(rawValue: "build_01JD8X00000000000000000002")!

    static func build(_ id: BuildID, _ state: BuildState) -> ImageBuild {
        ImageBuild(
            id: id.rawValue, kind: .project, projectId: "demo", agentId: "claude-code",
            trigger: .manual, state: state, startedAt: 1)
    }

    @Test func followsTheNewBuildInWholeLinesThenTheStoredRest() async throws {
        let store = try Store()
        let capture = DaemonCapture()
        // A build that existed before is not followed, even with a live log.
        try await store.insert(Self.build(Self.old, .running))
        try store.writeLive(Self.old, "old line\n")
        let tail = try await BuildLogTail.start(
            line: Self.line, folder: store.folder, database: store.database,
            output: capture.daemonOutput)
        await tail.poll()
        #expect(capture.outputText == "")

        try await store.insert(Self.build(Self.new, .running))
        try store.writeLive(Self.new, "one\npar")
        await tail.poll()
        #expect(capture.outputText == "one\n")
        try store.writeLive(Self.new, "one\npartial\nthree\n")
        await tail.poll()
        #expect(capture.outputText == "one\npartial\nthree\n")

        let full = "one\npartial\nthree\nlate note\n"
        let hash = try BlobStore(folder: store.folder).put(Data(full.utf8))
        await tail.finish(BuildReport(buildId: Self.new, outcome: .failed, logBlob: hash))
        #expect(capture.outputText == full)
        await store.remove()
    }

    @Test func aBuildThatEndedBetweenLooksIsWrittenWhole() async throws {
        let store = try Store()
        let capture = DaemonCapture()
        let tail = try await BuildLogTail.start(
            line: Self.line, folder: store.folder, database: store.database,
            output: capture.daemonOutput)
        let hash = try BlobStore(folder: store.folder).put(Data("all of it\n".utf8))
        await tail.finish(BuildReport(buildId: Self.new, outcome: .failed, logBlob: hash))
        #expect(capture.outputText == "all of it\n")
        await store.remove()
    }
}

/// The real services, on paths that end before any VM starts.
@Suite(.ownThreads) struct LiveForegroundServicesTests {
    static let runningBuild = BuildID(rawValue: "build_01JD8X00000000000000000009")!

    @Test func startUpRecoversAndSweepsBeforeABuildThatCannotStart() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let folder = try DataFolder.open(
            home: URL(fileURLWithPath: box.sandbox.home), storageRoot: box.dataRoot)
        let database = try AviaryDatabase(folder: folder)
        // What a dead daemon left: a running build, its build folder, and the staging folder of
        // that same build. The sweep skips a running build's staging folder, so the folder is
        // gone only when the recovery ran first.
        try await database.write { db in
            try ImageBuild(
                id: Self.runningBuild.rawValue, kind: .project, projectId: ConfigSandbox.webAppID,
                agentId: "claude-code", trigger: .manual, state: .running, startedAt: 1
            ).insert(db)
        }
        try await database.close()
        let buildFolder = folder.buildFolder(Self.runningBuild)
        let staging = folder.images.appendingPathComponent(".staging/\(Self.runningBuild.rawValue)")
        for url in [buildFolder, staging] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        let runner = box.runner(LiveForegroundServices.make)
        let status = await runner.run(box.imageBuild)

        // No base image exists, so the Golden build cannot start (69).
        #expect(status == DaemonExit.imageNotBuilt, "\(box.capture.errorText)")
        #expect(box.capture.errorText.contains(ImageStore.noBaseMessage))
        #expect(!FileManager.default.fileExists(atPath: buildFolder.path))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        let reopened = try AviaryDatabase(folder: folder)
        let build = try await reopened.read { db in
            try db.imageBuild(id: Self.runningBuild.rawValue)
        }
        #expect(build?.state == .failed)
        #expect(build?.failedStep == BuildDriver.interruptedReason)
        #expect(try await reopened.read { db in try VM.fetchCount(db) } == 0)
        try await reopened.close()
    }

    @Test func aProjectWithNoImageSectionUsesTheBase() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let folder = try DataFolder.open(
            home: URL(fileURLWithPath: box.sandbox.home), storageRoot: box.dataRoot)
        let database = try AviaryDatabase(folder: folder)
        let baseID = "base_01JD8X00000000000000000001"
        try await database.write { db in
            try Image(
                id: baseID, kind: .base, baseDefinition: "ubuntu-24.04", agentId: "claude-code",
                guest: .linux, version: 1, imageKey: String(repeating: "b", count: 64),
                digest: "sha256:" + String(repeating: "e", count: 64), state: .ready,
                current: true, path: "images/base/\(baseID)"
            ).insert(db)
        }
        try await database.close()
        // A base without its disk counts as missing.
        let version = folder.baseImageFolder(try #require(BaseImageID(rawValue: baseID)))
        try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
        try Data("disk".utf8).write(to: version.appendingPathComponent(VMManager.diskFileName))
        let status = await box.runner(LiveForegroundServices.make).run(
            ["image", "build", "--project", box.sandbox.home + "/Projects/api"] + box.options)
        #expect(status == DaemonExit.success, "\(box.capture.errorText)")
        #expect(box.capture.outputText.contains("use the base image \(baseID)"))
    }

    @Test func aBaseBuildWithNoImageBuilderIsRefusedAfterRecovery() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let status = await box.runner(LiveForegroundServices.make).run(
            ["base", "build"] + box.options)
        // The definition in the repository is pinned so the build gets
        // as far as the image builder, which the sandbox app does not hold. The refusal of an
        // unpinned agent is tested in BaseImageTests.
        #expect(status != DaemonExit.success, "\(box.capture.errorText)")
        #expect(box.capture.errorText.contains("The image builder is missing from the app"))
    }

    @Test func aMissingGuestBinaryStopsBeforeRecovery() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let status = await box.runner(LiveForegroundServices.make).run(
            box.imageBuild + ["--guest-binary", box.sandbox.folder + "/missing"])
        #expect(status == DaemonExit.failure)
        #expect(box.capture.errorText.contains("could not be read"))
    }
}
