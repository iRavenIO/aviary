import AviaryConfig
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

/// `image.rosetta` on its way from the project's file to the request the VM manager
/// gets, for every way a run's VM starts, and the refusal on a Mac without Rosetta.
@Suite struct RunRosettaTests {
    typealias R = RunRestartTests

    /// The words of `LinuxConfig` for a Mac without Rosetta, shortened.
    private static let missing = AviaryError(
        .invalidState, message: "Rosetta is not installed on this Mac.")

    // MARK: From the file to the frozen configuration

    /// The configuration of a run of a project with `image` and the policy `policy`, resolved
    /// from files in a temporary home.
    private static func frozen(image: String, policy: String? = nil) async throws
        -> FrozenRunConfig
    {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-rosetta-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(".aviary", isDirectory: true)
        let project = root.appendingPathComponent("projects/app-91c2e0", isDirectory: true)
        let work = home.appendingPathComponent("proj", isDirectory: true)
        for folder in [project, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: home) }
        try "schema: 1\nkind: Global\n".write(
            to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true,
            encoding: .utf8)
        try
            ("schema: 1\nkind: Project\nproject:\n  id: app-91c2e0\n  name: app\n  path: "
            + "\(work.path)\n\(image)")
            .write(
                to: project.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
        if let policy {
            let file = root.appendingPathComponent(ConfigRoot.policyFileName)
            try policy.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(physicalMemory: 16 << 30),
            memoryLimit: 16 << 30)
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: work.path, workingFolder: work.path,
            environment: [:], arguments: [])
        return try await resolver.resolve(request, projectFolder: work.path)
    }

    @Test func theProjectsFileTurnsItOnAndNothingElseDoes() async throws {
        #expect(try await Self.frozen(image: "").rosetta == false)
        #expect(try await Self.frozen(image: "image:\n  disk: 120GB\n").rosetta == false)
        #expect(try await Self.frozen(image: "image:\n  rosetta: false\n").rosetta == false)
        #expect(try await Self.frozen(image: "image:\n  rosetta: true\n").rosetta)
    }

    /// The key is the person's own (class `preference`): a policy that names it
    /// is not valid, and no run starts under a policy that is not valid.
    @Test func aPolicyThatNamesTheKeyIsRefused() async throws {
        await #expect(throws: AviaryError.self) {
            _ = try await Self.frozen(
                image: "image:\n  rosetta: true\n",
                policy: """
                    schema: 1
                    kind: Policy
                    id: acme
                    version: 7
                    force:
                      image:
                        rosetta: false
                    """)
        }
    }

    // MARK: From the frozen configuration to the VM

    @Test(arguments: [true, false])
    func aNewRunPassesTheValue(_ on: Bool) async throws {
        let w = World()
        var config = FrozenRunConfig(configHash: "h")
        config.rosetta = on
        w.config.set(config)
        // No Rosetta on this Mac stops only a run that asks for it.
        if !on { w.vms.noRosetta.withLock { $0 = Self.missing } }
        let started = try await w.startRunning()
        #expect(w.vms.rosettaStarts.withLock { $0 } == [on])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func aRunThatWaitedForItsImagePassesTheValue() async throws {
        let w = World()
        var config = FrozenRunConfig(configHash: "h")
        config.rosetta = true
        w.config.set(config)
        w.images.decide(.wait(startBuild: true, reason: "building the image"))
        let started = try await w.startRunning()
        #expect(w.vms.rosettaStarts.withLock { $0 } == [true])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// A resume reads the project's file of today, as for every other setting.
    @Test func aResumeTakesTheValueOfToday() async throws {
        let w = R.world()
        let old = try R.leave(w, try await R.template(w), vm: 901) {
            $0.state = .interrupted
            $0.keepRunning = false
            $0.vmDiskKept = true
        }
        var config = R.config
        config.rosetta = true
        w.config.set(config)
        var request = w.request(arguments: [])
        request.resumeOf = old.id.rawValue
        let new = try await w.coordinator.start(request)
        #expect(w.vms.rosettaStarts.withLock { $0 } == [false, true])
        try await w.coordinator.stop(new.runId)
    }

    /// A kept run comes back from its disk with the value; when the VM refuses the disk, so does
    /// the second start from the image.
    @Test(arguments: [false, true])
    func aKeptRunComesBackWithTheValue(_ diskRefused: Bool) async throws {
        let w = R.world()
        var config = R.config
        config.rosetta = true
        w.config.set(config)
        w.vms.script.withLock {
            $0.collectFrames = RunResumeTests.frames([
                ".claude/projects/-work/\(RunResumeTests.session).jsonl"
            ])
        }
        let template = try await R.template(w)
        if diskRefused {
            w.vms.failTakeOver.withLock {
                $0 = AviaryError(.invalidState, message: "Its image is another one.")
            }
        }
        try R.leave(w, template, vm: 901)
        try await R.boot(w)
        #expect(R.live(w).count == 1)
        #expect(
            w.vms.rosettaStarts.withLock { $0 }
                == (diskRefused ? [true, true, true] : [true, true]))
        try await R.end(w)
    }

    @Test func theDesktopRunPassesTheValue() async throws {
        let home = try DesktopRunTests.Home(folders: ["Documents"])
        let w = DesktopRunTests.world(home, first: "Documents")
        var config = FrozenRunConfig(configHash: "hash-1")
        config.filesystemMode = .direct
        config.rosetta = true
        w.config.set(config)
        let id = try await w.coordinator.ensureDesktopRun()
        #expect(w.vms.rosettaStarts.withLock { $0 } == [true])
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test(arguments: [true, false])
    func theVMManagerIsAskedForTheShare(_ on: Bool) throws {
        let w = World()
        let request = LiveRunVMHost.vmRequest(
            RunVMStart(
                runId: RunID(generator: RunCoordinator.idGenerator), image: FakeImages.image,
                cpus: 2, memoryBytes: 2 << 30, rosetta: on,
                share: try w.workspaces.openProject(path: "/work")))
        #expect(request.rosetta == on)
        #expect(request.role == .run)
    }

    // MARK: A Mac without Rosetta

    /// Refused with the reason, before a run, an image build or a VM exists.
    @Test func aMacWithoutRosettaStartsNothing() async throws {
        let w = World()
        var config = FrozenRunConfig(configHash: "h")
        config.rosetta = true
        w.config.set(config)
        w.images.decide(.wait(startBuild: true, reason: "building the image"))
        w.vms.noRosetta.withLock { $0 = Self.missing }
        let error = await #expect(throws: AviaryError.self) { _ = try await w.startRunning() }
        #expect(error == Self.missing)
        #expect(w.records.runs.isEmpty)
        #expect(!w.log.has("vms.start"))
        #expect(!w.progressLines.contains("building"))
    }

    /// Rosetta that could not be set up inside the VM fails the start and names the key.
    @Test func aGuestThatCouldNotSetRosettaUpFailsTheStart() async throws {
        let w = World()
        var config = FrozenRunConfig(configHash: "h")
        config.rosetta = true
        w.config.set(config)
        w.vms.script.withLock { $0.answer = .status("rosettaFailed") }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        let failure = w.records.failure(try #require(w.onlyRun).id)
        #expect(failure?.contains("image.rosetta") == true)
        w.expectClean(keptWorkspace: false)
    }

    /// Hooks that would be off fail the start in plain words.
    @Test func aGuestWithNoAgentFormFailsTheStart() async throws {
        let w = World()
        w.vms.script.withLock { $0.answer = .status("agentFormFailed") }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        let failure = w.records.failure(try #require(w.onlyRun).id)
        #expect(failure?.contains("hooks and home files would be off") == true)
        w.expectClean(keptWorkspace: false)
    }

    /// The disk of a kept run is not taken for a start that cannot work, and it is not mistaken
    /// for a disk the VM refused.
    @Test func aKeptRunOnAMacWithoutRosettaKeepsItsDisk() async throws {
        let w = R.world()
        var config = R.config
        config.rosetta = true
        w.config.set(config)
        let old = try R.leave(w, try await R.template(w), vm: 901)
        w.vms.noRosetta.withLock { $0 = Self.missing }
        try await R.boot(w)
        #expect(R.live(w).isEmpty)
        #expect(w.vms.takeOvers.withLock { $0.allSatisfy { $0 == nil } })
        #expect(w.records.run(old.id)?.vmDiskKept == true)
        #expect(await R.notes(w, old.id).contains(Self.missing.message))
    }
}
