import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// aviaryd's foreground mode. Nothing here starts a VM or the image builder: the
// services are fakes, or the real ones on paths that end before a VM.

/// The captured output of one aviaryd run.
final class DaemonCapture: Sendable {
    let output = Mutex(Data())
    let error = Mutex(Data())

    var outputText: String { String(decoding: output.withLock { $0 }, as: UTF8.self) }
    var errorText: String { String(decoding: error.withLock { $0 }, as: UTF8.self) }

    var daemonOutput: DaemonOutput {
        DaemonOutput(
            writeOutput: { data in self.output.withLock { $0.append(data) } },
            writeError: { data in self.error.withLock { $0.append(data) } })
    }
}

/// The shared AppSandbox (a configuration root, a data folder and an app `Contents` folder),
/// with a capture of aviaryd's output and the ways to run aviaryd in it.
struct DaemonSandbox {
    let app: AppSandbox
    let capture = DaemonCapture()

    init() throws { app = try AppSandbox() }

    var sandbox: ConfigSandbox { app.sandbox }
    var dataRoot: String { app.dataRoot }
    var contents: URL { app.contents }

    func remove() { app.remove() }

    /// The Debug options that point aviaryd at this sandbox.
    var options: [String] {
        ["--root", sandbox.root, "--data-root", dataRoot, "--app-contents", contents.path]
    }

    var imageBuild: [String] {
        ["image", "build", "--project", sandbox.webAppFolder] + options
    }

    let marks = ServerMarks()

    var environment: DaemonEnvironment {
        var environment = DaemonEnvironment(
            homeDirectory: sandbox.home, currentDirectory: sandbox.home,
            physicalMemory: 16 << 30, appContents: nil, output: capture.daemonOutput)
        environment.serverPolicyMarks = { [marks] _ in marks }
        return environment
    }

    var serverPolicy: ServerPolicyStore {
        ServerPolicyStore(folder: dataRoot + "/server-policy", marks: marks)
    }

    func runner(
        _ make: @escaping ForegroundServicesFactory, allowsDebugOptions: Bool = true
    ) -> ForegroundRunner {
        ForegroundRunner(
            environment: environment, makeServices: make, allowsDebugOptions: allowsDebugOptions)
    }

    /// Runs aviaryd with fake services.
    func run(_ arguments: [String], services: FakeServices) async -> Int32 {
        await runner { _ in
            services.made()
            return services
        }.run(arguments)
    }

    var dataFolderExists: Bool { FileManager.default.fileExists(atPath: dataRoot) }
}

/// Services that record the order of the calls and answer as told.
final class FakeServices: ForegroundServices {
    enum Answer: Sendable {
        case golden(GoldenBuildOutcome)
        case base(BaseBuildOutcome)
        case error(AviaryError)
        /// Waits for the task to be cancelled, then reports a cancelled build.
        case waitForCancel
    }

    let calls = Mutex<[String]>([])
    let golden = Mutex<GoldenBuildRequest?>(nil)
    let base = Mutex<BaseBuildRequest?>(nil)
    let makeCount = Mutex(0)
    let started = Mutex(false)
    let answer: Answer
    let recoverError: AviaryError?

    init(
        answer: Answer = .golden(.built(FakeServices.report(.built))),
        recoverError: AviaryError? = nil
    ) {
        self.answer = answer
        self.recoverError = recoverError
    }

    static let buildID = BuildID(rawValue: "build_01JD8X00000000000000000042")!

    static func report(_ outcome: BuildReport.Outcome, step: String? = nil) -> BuildReport {
        BuildReport(
            buildId: buildID, outcome: outcome,
            image: outcome == .built ? image(3) : nil, failedStep: step,
            message: outcome == .failed ? "The step exited with status 1." : nil)
    }

    static func image(_ version: Int) -> Image {
        Image(
            id: "img_01JD8X00000000000000000003", kind: .project, projectId: ConfigSandbox.webAppID,
            agentId: "claude-code", guest: .linux, version: version,
            imageKey: String(repeating: "a", count: 64),
            digest: "sha256:" + String(repeating: "d", count: 64), state: .ready, current: true,
            path: "images/project/img_01JD8X00000000000000000003")
    }

    func made() { makeCount.withLock { $0 += 1 } }

    private func record(_ call: String) { calls.withLock { $0.append(call) } }

    func recoverVMs() async throws(AviaryError) -> [String] {
        record("recoverVMs")
        return ["vm-007"]
    }

    func recoverBuilds() async throws(AviaryError) -> [String] {
        record("recoverBuilds")
        if let recoverError { throw recoverError }
        return ["build_01JD8X00000000000000000001"]
    }

    func sweepStaging() async -> [String] {
        record("sweepStaging")
        return []
    }

    func buildGolden(_ request: GoldenBuildRequest) async throws(AviaryError)
        -> GoldenBuildOutcome
    {
        record("buildGolden")
        golden.withLock { $0 = request }
        switch answer {
        case .golden(let outcome): return outcome
        case .error(let error): throw error
        case .waitForCancel:
            started.withLock { $0 = true }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return .built(Self.report(.cancelled))
        case .base: throw AviaryError(.internal, message: "a Golden build was not expected")
        }
    }

    func buildBase(_ request: BaseBuildRequest) async throws(AviaryError) -> BaseBuildOutcome {
        record("buildBase")
        base.withLock { $0 = request }
        switch answer {
        case .base(let outcome): return outcome
        case .error(let error): throw error
        default: throw AviaryError(.internal, message: "a base build was not expected")
        }
    }

    func close() async { record("close") }
}

@Suite struct ForegroundRunnerTests {
    // MARK: Start-up order

    @Test func recoversThenSweepsThenBuilds() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        let status = await box.run(box.imageBuild, services: services)
        #expect(status == DaemonExit.success, "\(box.capture.errorText)")
        #expect(
            services.calls.withLock { $0 }
                == ["recoverVMs", "recoverBuilds", "sweepStaging", "buildGolden", "close"])
        #expect(box.capture.errorText.contains("The VM vm-007"))
        #expect(box.capture.errorText.contains("build_01JD8X00000000000000000001"))
        #expect(box.capture.outputText.contains("Built version 3 (img_01JD8X00000000000000000003)"))
    }

    @Test func aFailedRecoveryStopsBeforeTheBuild() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices(recoverError: AviaryError(.internal, message: "disk gone"))
        let status = await box.run(box.imageBuild, services: services)
        #expect(status == DaemonExit.failure)
        #expect(services.calls.withLock { $0 } == ["recoverVMs", "recoverBuilds", "close"])
        #expect(box.capture.errorText.contains("disk gone"))
    }

    @Test func theRequestCarriesTheProjectAndItsImage() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        _ = await box.run(box.imageBuild, services: services)
        let request = try #require(services.golden.withLock { $0 })
        #expect(request.projectId == ConfigSandbox.webAppID)
        #expect(request.projectPath == box.sandbox.webAppFolder)
        #expect(request.agent.id == "claude-code")
        #expect(request.image?.aptPackages == ["jq"])
        #expect(request.configSchema == 1)
        #expect(ContentHash.isSHA256Hex(request.configHash))
        #expect(request.keepVM == false)
        #expect(request.keepVersions == ImageSettings.defaultKeepVersions)
        #expect(request.trigger == .manual)
    }

    @Test func aProjectWithNoImageSectionAsksForNoImage() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        let folder = box.sandbox.home + "/Projects/api"
        _ = await box.run(
            ["image", "build", "--project", folder] + box.options, services: services)
        let request = try #require(services.golden.withLock { $0 })
        #expect(request.projectId == ConfigSandbox.apiID)
        #expect(request.image == nil)
    }

    @Test func aRelativeProjectPathIsReadAgainstTheCurrentFolder() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        let status = await box.run(
            ["image", "build", "--project", "Projects/web-app"] + box.options, services: services)
        #expect(status == DaemonExit.success)
        #expect(services.golden.withLock { $0 }?.projectId == ConfigSandbox.webAppID)
    }

    @Test func baseBuildRecoversThenSweepsThenBuildsTheBase() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let report = FakeServices.report(.built)
        let services = FakeServices(
            answer: .base(
                BaseBuildOutcome(
                    report: report, downloadCached: true, durationMs: 4000, diskBytes: 3_000,
                    meetsDurationTarget: true, meetsDiskTarget: true, deletedVersions: [])))
        let status = await box.run(["base", "build"] + box.options, services: services)
        #expect(status == DaemonExit.success)
        #expect(
            services.calls.withLock { $0 }
                == ["recoverVMs", "recoverBuilds", "sweepStaging", "buildBase", "close"])
        #expect(services.base.withLock { $0 }?.agent.id == "claude-code")
        #expect(box.capture.outputText.contains("The build took 4 s and uses 3000 bytes of disk."))
    }

    // MARK: Exit statuses

    @Test(arguments: [
        (FakeServices.Answer.golden(.built(FakeServices.report(.built))), DaemonExit.success),
        (.golden(.reused(FakeServices.image(2))), DaemonExit.success),
        (.golden(.usesBase(FakeServices.image(1))), DaemonExit.success),
        (.golden(.built(FakeServices.report(.reused))), DaemonExit.success),
        (
            .golden(.built(FakeServices.report(.failed, step: "steps[0] node"))),
            DaemonExit.imageNotBuilt
        ),
        (.golden(.built(FakeServices.report(.cancelled))), DaemonExit.imageNotBuilt),
        (.error(AviaryError(.imageMissing, message: "no base")), DaemonExit.imageNotBuilt),
        (.error(AviaryError(.capacity, message: "13 GB")), DaemonExit.imageNotBuilt),
        (.error(AviaryError(.imageBuildFailed, message: "unpinned")), DaemonExit.imageNotBuilt),
        (.error(AviaryError(.invalidState, message: "Release")), DaemonExit.imageNotBuilt),
        (.error(AviaryError(.configInvalid, message: "image.runtimes")), DaemonExit.configInvalid),
        (.error(AviaryError(.internal, message: "oops")), DaemonExit.failure),
        (.error(AviaryError(.notFound, message: "no guest")), DaemonExit.failure),
    ])
    func eachOutcomeHasItsStatus(answer: FakeServices.Answer, expected: Int32) async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let status = await box.run(box.imageBuild, services: FakeServices(answer: answer))
        #expect(status == expected, "\(box.capture.errorText)")
    }

    @Test func aFailedBuildNamesTheStepAndTheLogCommand() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices(
            answer: .golden(.built(FakeServices.report(.failed, step: "steps[0] node"))))
        _ = await box.run(box.imageBuild, services: services)
        let text = box.capture.errorText
        #expect(text.contains("failed at step \"steps[0] node\": The step exited with status 1."))
        #expect(text.contains("aviary image logs \(FakeServices.buildID.rawValue)"))
    }

    @Test func cancellingTheTaskCancelsTheBuild() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices(answer: .waitForCancel)
        let runner = box.runner { _ in services }
        let arguments = box.imageBuild
        let task = Task { await runner.run(arguments) }
        for _ in 0..<500 where !services.started.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(services.started.withLock { $0 })
        task.cancel()
        #expect(await task.value == DaemonExit.imageNotBuilt)
        #expect(box.capture.errorText.contains("was cancelled"))
    }

    // MARK: Before the lock

    @Test func invalidConfigurationGives78AndTouchesNoDataFolder() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        try box.sandbox.write(
            "schema: 1\nkind: Global\nunknownKey: 1\n", to: box.sandbox.globalPath)
        let services = FakeServices()
        let status = await box.run(box.imageBuild, services: services)
        #expect(status == DaemonExit.configInvalid)
        #expect(services.makeCount.withLock { $0 } == 0)
        #expect(!box.dataFolderExists)
        #expect(box.capture.errorText.contains("unknownKey"))
    }

    @Test func aFolderWithNoProjectIsAUsageError() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        let elsewhere = box.sandbox.home + "/Elsewhere"
        let status = await box.run(
            ["image", "build", "--project", elsewhere] + box.options, services: services)
        #expect(status == DaemonExit.usage)
        #expect(box.capture.errorText.contains("No project is recorded for \(elsewhere)"))
        #expect(services.makeCount.withLock { $0 } == 0)
    }

    @Test func outsideTheAppWithNoContentsOptionIsAnInternalError() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        let status = await box.run(
            [
                "image", "build", "--project", box.sandbox.webAppFolder, "--root", box.sandbox.root,
                "--data-root", box.dataRoot,
            ], services: services)
        #expect(status == DaemonExit.failure)
        #expect(box.capture.errorText.contains("outside the Aviary app"))
        #expect(services.makeCount.withLock { $0 } == 0)
    }

    // MARK: The lock

    @Test func aSecondDaemonOnTheSameDataFolderIsAlreadyRunning() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        try FileManager.default.createDirectory(
            atPath: box.dataRoot, withIntermediateDirectories: true)
        guard
            case .acquired(let held) = try DataFolderLock.acquire(
                in: URL(fileURLWithPath: box.dataRoot), pid: 4242)
        else {
            Issue.record("the first lock was not acquired")
            return
        }
        let services = FakeServices()
        let status = await box.run(box.imageBuild, services: services)
        #expect(status == DaemonExit.unavailable)
        #expect(box.capture.errorText.contains("already running"))
        #expect(box.capture.errorText.contains("(process 4242)"))
        #expect(services.makeCount.withLock { $0 } == 0)
        #expect(services.calls.withLock { $0 }.isEmpty)

        held.release()
        let again = FakeServices()
        #expect(await box.run(box.imageBuild, services: again) == DaemonExit.success)
        #expect(again.calls.withLock { $0 }.first == "recoverVMs")
    }

    @Test func theLockIsReleasedWhenTheRunEnds() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        #expect(await box.run(box.imageBuild, services: FakeServices()) == DaemonExit.success)
        let attempt = try DataFolderLock.acquire(in: URL(fileURLWithPath: box.dataRoot))
        guard case .acquired = attempt else {
            Issue.record("the lock was still held after the run")
            return
        }
    }

    // MARK: The daemon log

    @Test func theRunWritesTheDaemonLog() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        _ = await box.run(box.imageBuild, services: FakeServices())
        let log = try String(contentsOfFile: box.dataRoot + "/logs/aviaryd.log", encoding: .utf8)
        #expect(log.contains("started in the foreground"))
        #expect(log.contains("The VM vm-007"))
        #expect(log.contains("ended with status 0"))
    }
}

/// The command line of aviaryd.
/// ADR 0015: `image build` and `base build` meet the server's policy.
@Suite struct ForegroundServerPolicyTests {
    @Test(arguments: [false, true])
    func aBuildIsRefusedWhenTheMarkCannotBeRead(base: Bool) async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        box.marks.unreadable.withLock { $0 = true }
        let services = FakeServices()
        let arguments = base ? ["base", "build"] + box.options : box.imageBuild
        #expect(await box.run(arguments, services: services) != DaemonExit.success)
        #expect(services.makeCount.withLock { $0 } == 0)
        #expect(box.capture.errorText.contains("server's policy"))
    }

    @Test func aBuildIsRefusedWhenTheServersDocumentIsChanged() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        _ = try box.serverPolicy.take(
            address: ServerDefaults.address,
            bytes: Data("schema: 1\nkind: Policy\nid: acme\nversion: 1\n".utf8), fetchedAt: 1)
        let folder = box.serverPolicy.folder
        for name in try FileManager.default.contentsOfDirectory(atPath: folder)
        where name.hasSuffix(".yaml") {
            try Data("changed".utf8).write(to: URL(fileURLWithPath: folder + "/" + name))
        }
        let services = FakeServices()
        #expect(await box.run(box.imageBuild, services: services) != DaemonExit.success)
        #expect(services.makeCount.withLock { $0 } == 0)
    }
}

@Suite struct ForegroundArgumentsTests {
    @Test func imageBuildTakesTheProjectTheAgentAndTheDebugOptions() throws {
        let command = try ForegroundArguments.parse([
            "image", "build", "--project", "/p", "--agent=claude-code", "--root", "/r",
            "--data-root=/d", "--guest-binary", "/g", "--app-contents", "/c",
        ])
        #expect(
            command
                == .imageBuild(
                    project: "/p", agent: "claude-code",
                    options: ForegroundOptions(
                        configRoot: "/r", dataRoot: "/d", guestBinary: "/g", appContents: "/c")))
    }

    @Test func baseBuildDefaultsToClaudeCode() throws {
        #expect(
            try ForegroundArguments.parse(["base", "build"])
                == .baseBuild(agent: "claude-code", options: ForegroundOptions()))
    }

    /// Every bundled agent is accepted, and the usage names them all.
    @Test func codexIsAcceptedAndTheUsageListsBothAgents() throws {
        #expect(
            try ForegroundArguments.parse(["base", "build", "--agent", "codex"])
                == .baseBuild(agent: "codex", options: ForegroundOptions()))
        #expect(
            try ForegroundArguments.parse(["image", "build", "--project", "/p", "--agent=codex"])
                == .imageBuild(project: "/p", agent: "codex", options: ForegroundOptions()))
        #expect(ForegroundArguments.usage.contains("[--agent claude-code|codex]"))
        #expect(
            throws: ForegroundUsageError(
                message: "--agent droid is not available in this version of Aviary; only "
                    + "claude-code and codex are.")
        ) { try ForegroundArguments.parse(["base", "build", "--agent", "droid"]) }
    }

    @Test func versionAndHelp() throws {
        #expect(try ForegroundArguments.parse(["--version"]) == .version)
        #expect(try ForegroundArguments.parse(["help"]) == .help)
    }

    @Test(arguments: [
        [String](),
        ["image"],
        ["image", "status"],
        ["run", "build"],
        ["image", "build"],
        ["image", "build", "--project"],
        ["image", "build", "--project", "/p", "--project", "/q"],
        ["image", "build", "--project", "/p", "extra"],
        ["image", "build", "--project", "/p", "--agent", "droid"],
        ["image", "build", "--project", "/p", "--agent", "my-agent"],
        ["base", "build", "--agent", "droid"],
        ["base", "build", "--agent", "../codex"],
        ["base", "build", "--agent", "Codex"],
        ["image", "build", "--project", "/p", "--unknown", "x"],
        ["base", "build", "--project", "/p"],
        ["--version", "extra"],
    ])
    func refusals(arguments: [String]) {
        #expect(throws: ForegroundUsageError.self) { try ForegroundArguments.parse(arguments) }
    }

    @Test(arguments: ForegroundArguments.debugOptionNames)
    func aReleaseBuildRefusesEachDebugOption(option: String) {
        #expect(
            throws: ForegroundUsageError(
                message: "\(option) exists only in Debug builds of aviaryd.")
        ) {
            try ForegroundArguments.parse(
                ["image", "build", "--project", "/p", option, "/x"], allowsDebugOptions: false)
        }
    }

    @Test func usageErrorsGive64AndTheUsage() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        let status = await box.run(["image", "build"], services: services)
        #expect(status == DaemonExit.usage)
        #expect(box.capture.errorText.contains("image build needs --project <path>."))
        #expect(box.capture.errorText.contains("usage: aviaryd image build"))
        #expect(services.makeCount.withLock { $0 } == 0)
    }

    @Test func aReleaseRunnerRefusesTheDataRoot() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let services = FakeServices()
        let status = await box.runner({ _ in services }, allowsDebugOptions: false).run(
            box.imageBuild)
        #expect(status == DaemonExit.usage)
        #expect(box.capture.errorText.contains("exists only in Debug builds"))
        #expect(!box.dataFolderExists)
    }

    @Test func versionPrintsTheVersion() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        #expect(await box.run(["--version"], services: FakeServices()) == DaemonExit.success)
        #expect(box.capture.outputText == "aviaryd 0.0.0\n")
    }

    @Test func theAppContentsAreFoundFromTheExecutable() {
        #expect(
            DaemonEnvironment.appContents(
                ofExecutable: URL(
                    fileURLWithPath: "/Applications/Aviary.app/Contents/MacOS/aviaryd"))?
                .path == "/Applications/Aviary.app/Contents")
        #expect(
            DaemonEnvironment.appContents(ofExecutable: URL(fileURLWithPath: "/tmp/debug/aviaryd"))
                == nil)
    }
}
