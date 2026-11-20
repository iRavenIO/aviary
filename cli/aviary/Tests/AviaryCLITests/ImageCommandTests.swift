import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import aviary

/// A data folder with a database in a temporary folder, filled with image records, and the
/// guest binary the key needs.
struct ImageSandbox {
    let sandbox: CLISandbox
    let dataRoot: String
    let guestBinary: String
    let folder: DataFolder
    let database: AviaryDatabase

    static let project = CLISandbox.webAppID
    static let now = EpochMicroseconds(Date().timeIntervalSince1970 * 1_000_000)
    static let day: EpochMicroseconds = 86_400 * 1_000_000
    static let baseID = "base_01JD8X00000000000000000001"
    static func imageID(_ number: Int) -> String {
        "img_01JD8X00000000000000000" + String(format: "%03d", number)
    }
    static let baseDigest = String(repeating: "e", count: 64)

    init() throws {
        sandbox = try CLISandbox()
        dataRoot = sandbox.folder + "/data"
        guestBinary = sandbox.folder + "/aviary-guest"
        try Data("guest".utf8).write(to: URL(fileURLWithPath: guestBinary))
        folder = try DataFolder.open(
            home: URL(fileURLWithPath: sandbox.home), storageRoot: dataRoot)
        database = try AviaryDatabase(folder: folder)
    }

    func remove() async {
        try? await database.close()
        sandbox.remove()
    }

    /// The options that point the command at this sandbox.
    var options: [String] {
        ["--root", sandbox.root, "--data-root", dataRoot, "--guest-binary", guestBinary]
    }

    func run(_ arguments: [String], in directory: String? = nil) async -> CLIResult {
        await sandbox.run(arguments + options, in: directory ?? sandbox.webAppFolder)
    }

    /// The image key of the project as the daemon computes it now.
    func currentKey() throws -> String {
        let session = ConfigSession(
            context: CLIContext.live(), root: ConfigRoot(path: sandbox.root))
        let resolved = try RunConfigResolver(loader: session.loader).resolve(
            session.loader.load(), projectFolder: sandbox.webAppFolder)
        let guest = try GuestBinary.read(at: URL(fileURLWithPath: guestBinary), appVersion: "0.0.0")
        return try ImageKey.compute(
            config: resolved.config, baseImageDigest: Self.baseDigest, guest: guest)
    }

    func base() -> Image {
        Image(
            id: Self.baseID, kind: .base, baseDefinition: "ubuntu-24.04", agentId: "claude-code",
            guest: .linux, version: 1, imageKey: String(repeating: "b", count: 64),
            digest: "sha256:" + Self.baseDigest, state: .ready, current: true,
            path: "images/base/\(Self.baseID)", builtAt: Self.now - Self.day)
    }

    func version(
        _ number: Int, key: String, current: Bool, state: ImageState = .ready,
        builtAt: EpochMicroseconds? = nil
    ) -> Image {
        Image(
            id: Self.imageID(number), kind: .project, projectId: Self.project,
            agentId: "claude-code",
            guest: .linux, version: number, imageKey: key,
            digest: "sha256:" + String(repeating: String(number), count: 64), state: state,
            current: current, path: "images/project/\(Self.imageID(number))",
            builtAt: builtAt ?? Self.now - Self.day, buildId: "build_\(number)")
    }

    func build(
        _ id: String, state: BuildState, key: String? = nil, started: EpochMicroseconds,
        failedStep: String? = nil, logBlob: String? = nil
    ) -> ImageBuild {
        ImageBuild(
            id: id, kind: .project, projectId: Self.project, agentId: "claude-code",
            trigger: .config, state: state, imageKey: key, startedAt: started,
            endedAt: state == .queued || state == .running ? nil : started + 1_000_000,
            failedStep: failedStep, logBlob: logBlob)
    }

    func insert(_ images: [Image] = [], builds: [ImageBuild] = [], vms: [VM] = []) async throws {
        try await database.write { db in
            for item in images { try item.insert(db) }
            for item in builds { try item.insert(db) }
            for item in vms { try item.insert(db) }
        }
    }

    func vm(_ number: Int, image: String, state: VMState = .running) -> VM {
        VM(
            id: VMID(number: number)!, kind: .run, imageId: AnyImageID(rawValue: image),
            guest: .linux, state: state, createdAt: Self.now)
    }

    /// Stores `text` as a blob and returns its hash.
    func blob(_ text: String) throws -> String {
        try BlobStore(folder: folder).put(Data(text.utf8))
    }
}

/// `aviary image status, list, logs` (plan task 14, spec 14.2, 8.6), run in process against
/// a temporary configuration root and data folder.
@Suite struct ImageCommandTests {
    // MARK: status

    @Test func missingWhenNoDatabaseExistsAndNothingIsCreated() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let data = sandbox.folder + "/nodata"
        let result = await sandbox.run(
            ["image", "status", "--root", sandbox.root, "--data-root", data],
            in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.hasPrefix("Status: Missing\n"))
        #expect(result.output.contains("Version: none"))
        #expect(result.output.contains("Runs: start the first build and wait for it"))
        #expect(!FileManager.default.fileExists(atPath: data))
    }

    @Test func readyPrintsVersionDigestAndInUseCount() async throws {
        let fixture = try ImageSandbox()
        let key = try fixture.currentKey()
        try await fixture.insert(
            [fixture.base(), fixture.version(3, key: key, current: true)],
            vms: [
                fixture.vm(1, image: ImageSandbox.imageID(3)),
                fixture.vm(2, image: ImageSandbox.imageID(3)),
                fixture.vm(3, image: ImageSandbox.imageID(3), state: .stopped),
            ])
        let result = await fixture.run(["image", "status"])
        #expect(result.status == ExitStatus.valid)
        #expect(result.error.isEmpty)
        let digest = "sha256:" + String(repeating: "3", count: 64)
        #expect(result.output.hasPrefix("Status: Ready\n"))
        #expect(result.output.contains("Project: \(ImageSandbox.project)\n"))
        #expect(result.output.contains("Version: 3 (\(ImageSandbox.imageID(3)))\n"))
        #expect(result.output.contains("Digest: \(digest)\n"))
        #expect(result.output.contains("In use: 2\n"))
        #expect(result.output.contains("Runs: use version 3\n"))
        await fixture.remove()
    }

    @Test func outdatedWhenTheKeyNoLongerMatches() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert(
            [
                fixture.base(),
                fixture.version(1, key: String(repeating: "0", count: 64), current: true),
            ])
        let result = await fixture.run(["image", "status"])
        #expect(result.output.hasPrefix("Status: Outdated\n"))
        #expect(
            result.output.contains(
                "Outdated: the image settings, the base image or the guest changed"))
        #expect(result.output.contains("This run uses it until a new version is built."))
        await fixture.remove()
    }

    @Test func outdatedWhenPastTheAgeLimit() async throws {
        let fixture = try ImageSandbox()
        let key = try fixture.currentKey()
        try await fixture.insert(
            [
                fixture.base(),
                fixture.version(
                    1, key: key, current: true, builtAt: ImageSandbox.now - 15 * ImageSandbox.day),
            ])
        let result = await fixture.run(["image", "status"])
        #expect(result.output.hasPrefix("Status: Outdated\n"))
        #expect(result.output.contains("Outdated: it is older than 14 days"))
        await fixture.remove()
    }

    @Test func buildingShowsTheBuildAndTheVersionARunUses() async throws {
        let fixture = try ImageSandbox()
        let key = try fixture.currentKey()
        try await fixture.insert(
            [fixture.base(), fixture.version(1, key: key, current: true)],
            builds: [fixture.build("build_2", state: .running, key: key, started: ImageSandbox.now)]
        )
        let result = await fixture.run(["image", "status"])
        #expect(result.output.hasPrefix("Status: Building\n"))
        #expect(result.output.contains("Build: build_2 is running\n"))
        #expect(result.output.contains("Version: 1 (\(ImageSandbox.imageID(1)))\n"))
        #expect(result.output.contains("A new image version is building."))
        await fixture.remove()
    }

    @Test func buildingWithNoVersionMakesARunWait() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert(
            builds: [fixture.build("build_1", state: .queued, started: ImageSandbox.now)])
        let result = await fixture.run(["image", "status"])
        #expect(result.output.hasPrefix("Status: Building\n"))
        #expect(result.output.contains("Runs: wait for the build that is running\n"))
        await fixture.remove()
    }

    @Test func buildFailedShowsTheStepAndKeepsThePreviousVersion() async throws {
        let fixture = try ImageSandbox()
        let key = try fixture.currentKey()
        try await fixture.insert(
            [fixture.base(), fixture.version(1, key: key, current: true)],
            builds: [
                fixture.build(
                    "build_2", state: .failed, key: key, started: ImageSandbox.now,
                    failedStep: "install-deps")
            ])
        let result = await fixture.run(["image", "status"])
        #expect(result.output.hasPrefix("Status: Build failed\n"))
        #expect(result.output.contains("Last build: build_2 failed at step \"install-deps\"\n"))
        #expect(result.output.contains("Version: 1 (\(ImageSandbox.imageID(1)))\n"))
        #expect(result.output.contains("The last image build failed."))
        await fixture.remove()
    }

    @Test func buildFailedWithNoVersionFailsTheRun() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert(
            [fixture.base()],
            builds: [
                fixture.build(
                    "build_1", state: .failed, key: nil, started: ImageSandbox.now, failedStep: "x")
            ])
        let result = await fixture.run(["image", "status"])
        #expect(result.output.hasPrefix("Status: Build failed\n"))
        #expect(result.output.contains("Runs: fail."))
        await fixture.remove()
    }

    @Test func aMissingGuestBinaryIsSaidOnStandardError() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert(
            [
                fixture.base(),
                fixture.version(1, key: String(repeating: "0", count: 64), current: true),
            ])
        let result = await fixture.sandbox.run(
            [
                "image", "status", "--root", fixture.sandbox.root, "--data-root", fixture.dataRoot,
                "--guest-binary", fixture.sandbox.folder + "/none",
            ], in: fixture.sandbox.webAppFolder)
        #expect(result.status == ExitStatus.valid)
        #expect(result.error.contains("the image key was not checked"))
        // Without the key, the old key cannot make the image Outdated.
        #expect(result.output.hasPrefix("Status: Ready\n"))
        await fixture.remove()
    }

    @Test func anAgentOtherThanClaudeCodeIsRefusedWithTheGateMessage() async throws {
        let fixture = try ImageSandbox()
        let result = await fixture.run(["image", "status", "--agent", "codex"])
        #expect(result.status == ExitStatus.usage)
        #expect(result.output.isEmpty)
        #expect(result.error.contains("not available in this version"))
        #expect(result.error.contains("use --agent claude-code"))
        let accepted = await fixture.run(["image", "status", "--agent", "claude-code"])
        #expect(accepted.status == ExitStatus.valid)
        await fixture.remove()
    }

    @Test func statusOutsideAProjectIsRefused() async throws {
        let fixture = try ImageSandbox()
        let result = await fixture.run(["image", "status"], in: fixture.sandbox.home)
        #expect(result.status == ExitStatus.usage)
        #expect(result.error.contains("No project is recorded"))
        await fixture.remove()
    }

    @Test func theCommandsNeverChangeTheDatabase() async throws {
        let fixture = try ImageSandbox()
        let key = try fixture.currentKey()
        let hash = try await fixture.blob("line\n")
        try await fixture.insert(
            [fixture.base(), fixture.version(1, key: key, current: true)],
            builds: [
                fixture.build(
                    "build_1", state: .succeeded, key: key, started: ImageSandbox.now,
                    logBlob: hash)
            ])
        try await fixture.database.close()
        let before = try Data(contentsOf: fixture.database.url)
        let entries = try FileManager.default.contentsOfDirectory(atPath: fixture.dataRoot).sorted()
        let everything = Self.tree(fixture.dataRoot)
        for command in [["image", "status"], ["image", "list"], ["image", "logs"]] {
            let result = await fixture.run(command)
            #expect(result.status == ExitStatus.valid)
        }
        #expect(try Data(contentsOf: fixture.database.url) == before)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: fixture.dataRoot).sorted()
                == entries)
        #expect(Self.tree(fixture.dataRoot) == everything, "no path or mode changed anywhere")
        fixture.sandbox.remove()
    }

    /// Every path under `root` with its mode.
    private static func tree(_ root: String) -> [String: mode_t] {
        var result: [String: mode_t] = [:]
        var info = stat()
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? [] {
            if lstat(root + "/" + path, &info) == 0 { result[path] = info.st_mode }
        }
        return result
    }

    // MARK: list

    @Test func listShowsBaseImagesAndTheProjectsVersions() async throws {
        let fixture = try ImageSandbox()
        let key = try fixture.currentKey()
        try await fixture.insert(
            [
                fixture.base(),
                fixture.version(1, key: key, current: false, state: .superseded),
                fixture.version(2, key: key, current: true),
            ],
            vms: [fixture.vm(1, image: ImageSandbox.imageID(2))])
        let result = await fixture.run(["image", "list"])
        #expect(result.status == ExitStatus.valid)
        let lines = result.output.split(separator: "\n", omittingEmptySubsequences: false).map(
            String.init)
        #expect(lines.first == "Base images")
        #expect(
            lines.contains {
                $0.hasPrefix("ubuntu-24.04") && $0.contains(ImageSandbox.baseID)
                    && $0.contains("sha256:eeeeeeeeeeee")
            })
        #expect(lines.contains("Image versions of project \(ImageSandbox.project)"))
        let versions = lines.drop { !$0.hasPrefix("Agent") }
        let rows = Array(versions.prefix(3))
        #expect(rows.count == 3)
        #expect(
            rows[1].hasPrefix("claude-code") && rows[1].contains(ImageSandbox.imageID(2))
                && rows[1].contains("yes"))
        #expect(rows[1].hasSuffix("1"))
        #expect(
            rows[2].contains(ImageSandbox.imageID(1)) && rows[2].contains("superseded")
                && rows[2].contains("no"))
        await fixture.remove()
    }

    @Test func listWithNothingBuiltSaysNone() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["image", "list", "--root", sandbox.root, "--data-root", sandbox.folder + "/none"],
            in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.valid)
        #expect(
            result.output
                == "Base images\n  none\n\nImage versions of project \(CLISandbox.webAppID)\n  none\n"
        )
    }

    @Test func listOutsideAProjectShowsTheBaseImagesOnly() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert([fixture.base()])
        let result = await fixture.run(["image", "list"], in: fixture.sandbox.home)
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.contains(ImageSandbox.baseID))
        #expect(!result.output.contains("Image versions"))
        #expect(result.error.contains("No project is recorded"))
        await fixture.remove()
    }

    // MARK: logs

    @Test func logsOfAnEndedBuildCameFromTheStoredBlob() async throws {
        let fixture = try ImageSandbox()
        let hash = try fixture.blob("[00:00:01] step one\n[00:00:02] step two failed\n")
        try await fixture.insert(
            builds: [
                fixture.build(
                    "build_1", state: .failed, started: ImageSandbox.now, failedStep: "two",
                    logBlob: hash)
            ])
        let result = await fixture.run(["image", "logs", "build_1"], in: fixture.sandbox.home)
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == "[00:00:01] step one\n[00:00:02] step two failed\n")
        await fixture.remove()
    }

    @Test func logsWithoutAnIdShowTheLatestBuildOfTheProject() async throws {
        let fixture = try ImageSandbox()
        let old = try fixture.blob("old\n")
        let new = try fixture.blob("new\n")
        try await fixture.insert(
            builds: [
                fixture.build(
                    "build_1", state: .succeeded, started: ImageSandbox.now - 1_000_000,
                    logBlob: old),
                fixture.build(
                    "build_2", state: .succeeded, started: ImageSandbox.now, logBlob: new),
            ])
        let result = await fixture.run(["image", "logs"])
        #expect(result.output == "new\n")
        await fixture.remove()
    }

    @Test func logsOfARunningBuildCameFromTheLiveFile() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert(
            builds: [fixture.build("build_1", state: .running, started: ImageSandbox.now)])
        let live = URL(
            fileURLWithPath: fixture.dataRoot + "/images/.building/build_1", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("so far\nhalf".utf8).write(
            to: live.appendingPathComponent(ImageSession.liveLogName))
        let result = await fixture.run(["image", "logs", "build_1"])
        #expect(result.output == "so far\nhalf")
        await fixture.remove()
    }

    @Test func logsOfABuildWithNoLogYetSaySo() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert(
            builds: [fixture.build("build_1", state: .queued, started: ImageSandbox.now)])
        let result = await fixture.run(["image", "logs", "build_1"])
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.isEmpty)
        #expect(result.error.contains("has no log yet"))
        await fixture.remove()
    }

    @Test func logsOfAnUnknownBuildAreAUsageError() async throws {
        let fixture = try ImageSandbox()
        let result = await fixture.run(["image", "logs", "build_9"])
        #expect(result.status == ExitStatus.usage)
        #expect(result.error.contains("No build build_9 exists"))
        let none = await fixture.run(["image", "logs"])
        #expect(none.status == ExitStatus.usage)
        #expect(none.error.contains("No build exists for this project"))
        await fixture.remove()
    }

    @Test func aDamagedBlobIsAnInternalError() async throws {
        let fixture = try ImageSandbox()
        let hash = try fixture.blob("text\n")
        try await fixture.insert(
            builds: [
                fixture.build(
                    "build_1", state: .succeeded, started: ImageSandbox.now, logBlob: hash)
            ])
        let path = try BlobStore(folder: fixture.folder).path(forHash: hash)
        try Data("not lz4".utf8).write(to: path)
        let result = await fixture.run(["image", "logs", "build_1"])
        #expect(result.status == ExitStatus.failure)
        #expect(result.error.contains("damaged"))
        await fixture.remove()
    }

    /// Follow mode prints the live log as it grows and ends when the build ends, with the
    /// whole stored log in place of the live file.
    @Test func followEndsWhenTheBuildEnds() async throws {
        let fixture = try ImageSandbox()
        try await fixture.insert(
            builds: [fixture.build("build_1", state: .running, started: ImageSandbox.now)])
        let live = URL(
            fileURLWithPath: fixture.dataRoot + "/images/.building/build_1", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        let file = live.appendingPathComponent(ImageSession.liveLogName)
        try Data("one\n".utf8).write(to: file)
        let hash = try fixture.blob("one\ntwo\nthree\n")
        let database = fixture.database

        let writer = Task {
            try await Task.sleep(for: .milliseconds(600))
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("two\nthr".utf8))
            try handle.close()
            try await Task.sleep(for: .milliseconds(600))
            try await database.write { db in
                try db.execute(
                    sql: "UPDATE image_builds SET state = 'succeeded', logBlob = ? WHERE id = ?",
                    arguments: [hash, "build_1"])
            }
        }
        let result = await fixture.run(["image", "logs", "build_1", "-f"])
        try await writer.value
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == "one\ntwo\nthree\n")
        await fixture.remove()
    }

    @Test func followOfAnEndedBuildPrintsAndReturnsAtOnce() async throws {
        let fixture = try ImageSandbox()
        let hash = try fixture.blob("done\n")
        try await fixture.insert(
            builds: [
                fixture.build(
                    "build_1", state: .succeeded, started: ImageSandbox.now, logBlob: hash)
            ])
        let result = await fixture.run(["image", "logs", "build_1", "--follow"])
        #expect(result.output == "done\n")
        await fixture.remove()
    }
}
