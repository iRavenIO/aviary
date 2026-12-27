import AviaryKit
import AviaryTelemetry
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

@Suite struct RunCoordinatorTests {
    // MARK: The way through

    @Test func successCallsPartsInOrder() async throws {
        let w = World()
        let started = try await w.startRunning()
        #expect(w.records.run(started.runId)?.state == .running)
        w.agentExits(code: 3)
        let end = await w.coordinator.end(of: started.runId)
        #expect(end == .completed(code: 3, signal: 0))
        #expect(
            w.log.all == [
                "workspaces.open", "share.close", "projects.create", "images.choose",
                "records.insert", "records.setImage", "workspaces.open", "share.verify",
                "vms.start", "records.setVM", "workspaces.build",
                "channels.waitForHello",
                "relay.make", "channels.attachTerminal", "send.configureRun", "send.startAgent",
                "relay.start", "records.running", "relay.close", "vms.stop",
                "workspaces.finish", "workspaces.discardVM", "share.close", "records.setExit",
                "records.completed",
            ])
        let run = try #require(w.records.run(started.runId))
        #expect(run.state == .completed)
        #expect(run.exitCode == 3)
        // The image id, version and digest are recorded.
        #expect(run.imageVersion == 4)
        #expect(run.imageDigest == "sha256:abcd")
        #expect(run.imageId == FakeImages.image.id)
        w.expectClean(keptWorkspace: true)
        let line = try #require(await w.coordinator.resultLine(for: started.runId))
        #expect(line.contains("finished in"))
        #expect(line.contains("changes kept in"))
        #expect(line.contains("workspace"))
    }

    /// The agent's `skipPermissionsArgs` go into the command line only when
    /// `run.agent.skipPermissions` is true, before the configuration's and the user's arguments.
    @Test func skipPermissionsArgsAreAddedOnlyWhenTheSettingIsOn() async throws {
        for (skip, expected) in [
            (false, ["claude", "--version"]),
            (true, ["claude", "--dangerously-skip-permissions", "--version"]),
        ] {
            let w = World()
            w.config.set(FrozenRunConfig(skipPermissions: skip, configHash: "h"))
            _ = try await w.startRunning()
            let channels = try #require(w.vms.firstChannels)
            guard case .configureRun(let configure)? = channels.sent.first else {
                Issue.record("expected configureRun")
                return
            }
            #expect(configure.argv == expected, "skip \(skip)")
            w.agentExits()
        }
    }

    @Test func terminalIsAttachedBeforeTheAgentStarts() async throws {
        let w = World()
        _ = try await w.startRunning()
        let attach = try #require(w.log.index(of: "channels.attachTerminal"))
        let start = try #require(w.log.index(of: "send.startAgent"))
        #expect(attach < start)
        w.agentExits()
    }

    @Test func configureRunAndStartAgentCarryTheRequest() async throws {
        let w = World()
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        guard case .configureRun(let configure)? = channels.sent.first,
            case .startAgent(let agent)? = channels.sent.dropFirst().first
        else {
            Issue.record("expected configureRun then startAgent")
            return
        }
        #expect(configure.runId == started.runId.rawValue)
        #expect(configure.mountPath == World.projectPath)
        #expect(configure.workingFolder == World.projectPath + "/sub")
        #expect(
            configure.guestUser
                == RunGuestUser(name: "agent", uid: 1000, gid: 1000, home: "/home/agent"))
        #expect(configure.argv == ["claude", "--version"])
        #expect(configure.caCertificate.isEmpty)
        #expect(agent.stdin == .tty)
        #expect(agent.term == "xterm-256color")
        w.agentExits()
    }

    @Test func agentExitedBySignalRecordsOnePlusSignalCode() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.agentExits(code: 0, signal: 9)
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.records.run(started.runId)?.exitCode == 137)
        #expect(w.records.run(started.runId)?.state == .completed)
    }

    @Test func exitFromTheRelayAloneEndsTheRun() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.relays.handlers.withLock { $0 }?.exitDelivered(5, 0)
        let end = await w.coordinator.end(of: started.runId)
        #expect(end == .completed(code: 5, signal: 0))
        w.expectClean(keptWorkspace: true)
    }

    // MARK: Stop and client close

    @Test func stopSendsTermAndEndsInterruptedWithWorkspaceKept() async throws {
        let w = World()
        let started = try await w.startRunning()
        try await w.coordinator.stop(started.runId)
        #expect(w.vms.firstChannels?.sent.contains(.signal(.term)) == true)
        let run = try #require(w.records.run(started.runId))
        #expect(run.state == .interrupted)
        w.expectClean(keptWorkspace: true)
        #expect(await w.coordinator.activeRuns.isEmpty)
    }

    @Test func stopEndsTheRunWhenTheAgentIgnoresTerm() async throws {
        let w = World()
        w.vms.script.withLock { $0.exitOnTerm = false }
        let started = try await w.startRunning()
        try await w.coordinator.stop(started.runId)
        #expect(w.records.run(started.runId)?.state == .interrupted)
        #expect(w.log.has("vms.stop"))
        w.expectClean(keptWorkspace: true)
    }

    @Test func closedTerminalEndsAsAStop() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.relays.handlers.withLock { $0 }?.clientClosed()
        let end = await w.coordinator.end(of: started.runId)
        #expect(end == .interrupted(.clientClosed))
        #expect(w.vms.firstChannels?.sent.contains(.signal(.term)) == true)
        #expect(w.records.run(started.runId)?.state == .interrupted)
        w.expectClean(keptWorkspace: true)
    }

    @Test func stopOfAnUnknownRunIsRefused() async {
        let w = World()
        let id = RunID(generator: ULIDGenerator())
        await #expect(throws: AviaryError.self) { try await w.coordinator.stop(id) }
    }

    @Test func stopWhileQueuedEndsInterruptedAndLeavesNothing() async throws {
        let w = World()
        w.images.decide(.wait(startBuild: true, reason: "building the image"))
        w.images.blockBuild.withLock { $0 = true }
        let task = Task { try await w.startRunning() }
        while w.records.runs.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let id = try #require(w.onlyRun?.id)
        #expect(w.records.run(id)?.state == .queued)
        try await w.coordinator.stop(id)
        await #expect(throws: AviaryError.self) { try await task.value }
        #expect(w.records.run(id)?.state == .interrupted)
        #expect(!w.log.has("vms.start"))
        w.expectClean(keptWorkspace: false)
    }

    // MARK: Queued runs and images

    @Test func queuedRunWaitsForTheBuildAndThenRuns() async throws {
        let w = World()
        w.images.decide(.wait(startBuild: true, reason: "building the image"))
        let started = try await w.startRunning()
        #expect(w.records.history(started.runId) == [.queued, .starting, .running])
        #expect(w.progressLines.contains("building the image"))
        #expect(w.progressLines.contains("building"))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// The version chosen before the run had a row was deleted
    /// in that gap. Once the row holds the run, the image is chosen once more and the run boots
    /// the new choice.
    @Test func aChosenImageThatWentIsChosenAgainOnce() async throws {
        let w = World()
        let old = RunImage(
            id: .base(BaseImageID(generator: ULIDGenerator())), version: 1, digest: "sha256:01",
            disk: URL(fileURLWithPath: "/nonexistent/old.raw"))
        w.images.firstDecisions.withLock { $0 = [.boot(old, warning: nil)] }
        w.images.gone.withLock { $0 = [old.id.rawValue] }
        let started = try await w.startRunning()
        let chosen = w.records.image(started.runId)
        let chooses = w.images.chooseSettings.withLock { $0.count }
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(chosen == FakeImages.image)
        #expect(chooses == 2)
    }

    /// Negative: a chosen image that is still there is not chosen again.
    @Test func aChosenImageThatStaysIsChosenOnce() async throws {
        let w = World()
        let started = try await w.startRunning()
        let chooses = w.images.chooseSettings.withLock { $0.count }
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(chooses == 1)
    }

    /// Negative: when the new choice fails too, the run fails with its sentence and boots
    /// nothing.
    @Test func aChosenImageThatWentWithNothingElseFailsTheRun() async throws {
        let w = World()
        w.images.firstDecisions.withLock { $0 = [.boot(FakeImages.image, warning: nil)] }
        w.images.gone.withLock { $0 = [FakeImages.image.id.rawValue] }
        w.images.decide(.fail("No base image is built."))
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        #expect(!w.log.has("vms.start"))
        #expect(w.onlyRun?.state == .failed)
    }

    @Test func missingImageRefusesTheRunBeforeItExists() async {
        let w = World()
        w.images.decide(.fail("No base image is built. Run aviary image build."))
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        #expect(w.records.runs.isEmpty)
        #expect(!w.log.has("vms.start"))
    }

    @Test func imageWarningTravelsWithTheReply() async throws {
        let w = World()
        w.images.decide(.boot(FakeImages.image, warning: "The image is outdated."))
        let started = try await w.startRunning()
        #expect(started.warnings == ["The image is outdated."])
        w.agentExits()
    }

    // MARK: Frozen configuration

    @Test func frozenConfigurationIgnoresLaterChanges() async throws {
        let w = World(network: .policy)
        let strict = FrozenRunConfig(
            allowRuleCount: 6, effectiveConfig: .object(["a": .int(1)]), configHash: "hash-1")
        w.config.set(strict)
        let started = try await w.startRunning()
        let bannerAtStart = try #require(await w.coordinator.banner(for: started.runId))
        // The project file changes during the run: the next resolution would differ.
        w.config.set(FrozenRunConfig(networkMode: .open, configHash: "hash-2"))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.config.calls == 1)
        let run = try #require(w.records.run(started.runId))
        #expect(run.configHash == "hash-1")
        #expect(run.effectiveConfig == .object(["a": .int(1)]))
        #expect(await w.coordinator.banner(for: started.runId) == bannerAtStart)
        #expect(bannerAtStart.contains("allowlist (6 rules)"))
    }

    // MARK: Recovery

    /// A stored Paused run that no session drives is Interrupted by the recovery, so it is not
    /// the live run of its chain: a resume starts a new run.
    @Test func aPausedRunWithoutASessionDoesNotBlockItsChainAfterRecovery() async throws {
        let w = World()
        let ids = ULIDGenerator()
        func seed(_ state: RunState, of parent: Run?) -> Run {
            var run = Run(
                id: RunID(generator: ids), projectId: "proj-abc123", agentId: "claude-code",
                state: state, cwd: World.projectPath, profile: "strict",
                filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist)
            run.startedAt = 1
            run.resumeOf = parent?.id.rawValue
            w.records.seed(run)
            return run
        }
        let first = seed(.completed, of: nil)
        let paused = seed(.paused, of: first)
        _ = try await w.coordinator.recover()
        #expect(w.records.run(paused.id)?.state == .interrupted)

        // A live run of the chain would be answered with a launch of that run. This agent keeps
        // no state to resume, so the chain without a live run is refused for that reason.
        var request = w.request(arguments: [])
        request.resumeOf = first.id.rawValue
        do {
            let launch = try await w.coordinator.start(request) { _ in }
            Issue.record("the start was answered with run \(launch.runId.rawValue)")
        } catch let error as AviaryError {
            #expect(error.message.contains("cannot be resumed"))
        }
    }

    @Test func recoveryMarksEveryActiveRunInterrupted() async throws {
        let w = World()
        let ids = ULIDGenerator()
        func seed(_ state: RunState, vm: VMID?) -> Run {
            let run = Run(
                id: RunID(generator: ids), projectId: "proj-abc123", agentId: "claude-code",
                vmId: vm, state: state, cwd: World.projectPath, profile: "strict",
                filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist)
            w.records.seed(run)
            return run
        }
        let queued = seed(.queued, vm: nil)
        let starting = seed(.starting, vm: nil)
        let vm = VMID(number: 7) ?? "vm-7"
        let running = seed(.running, vm: vm)
        let done = seed(.completed, vm: nil)
        // The dead daemon's VM folder, with a workspace the agent had edited.
        let share = w.root.appendingPathComponent("vms/\(vm.rawValue)/share/workspace")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)

        let changed = try await w.coordinator.recover()
        #expect(Set(changed) == [queued.id, starting.id, running.id])
        #expect(w.vms.recovered)
        for run in [queued, starting, running] {
            #expect(w.records.run(run.id)?.state == .interrupted)
            #expect(w.records.run(run.id)?.endedAt != nil)
        }
        #expect(w.records.run(done.id)?.state == .completed)
        #expect(w.entries("vms").isEmpty)
        #expect(w.entries("runs/\(running.id.rawValue)").contains("workspace"))
        // A second recovery has nothing left to do.
        #expect(try await w.coordinator.recover().isEmpty)
    }

    // MARK: Failure points

    @Test(
        "Each failure point leaves no VM folder and a Failed run with its reason",
        arguments: FailurePoint.allCases)
    func failurePointCleansUp(point: FailurePoint) async throws {
        let w = World()
        point.arm(w)
        let error = await #expect(throws: AviaryError.self) { try await w.startRunning() }
        let run = try #require(w.onlyRun)
        #expect(run.state == .failed)
        let reason = try #require(w.records.failure(run.id))
        #expect(reason.contains(point.reason), "reason was: \(reason)")
        #expect(error?.message.contains(point.reason) == true)
        #expect(w.records.history(run.id).last == .failed)
        w.expectClean(keptWorkspace: false)
        #expect(await w.coordinator.activeRuns.isEmpty)
    }

    @Test func lowDiskStopsTheRunBeforeAnyShareExists() async throws {
        let w = World()
        w.free.withLock { $0 = 1 << 30 }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        #expect(w.onlyRun?.state == .failed)
        // Only the early check of the root opened the project; no share was made for the VM.
        #expect(w.log.all.filter { $0 == "workspaces.open" }.count == 1)
        #expect(!w.log.has("vms.start"))
    }

    @Test func vmThatCannotBeStoppedKeepsItsFolderAndFailsTheRun() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.vms.failStop.withLock { $0 = AviaryError(.internal, message: "stop failed") }
        w.agentExits()
        let end = await w.coordinator.end(of: started.runId)
        guard case .failed(let reason) = end else {
            Issue.record("expected Failed, got \(String(describing: end))")
            return
        }
        #expect(reason.contains("could not be stopped"))
        // The VM may still run, so its folder stays for the restart sweep.
        #expect(!w.entries("vms").isEmpty)
    }

    // MARK: Trust boundary: a guest or a share that misbehaves

    @Test func shareRootThatFailsVerificationStopsTheRunBeforeTheVMStarts() async throws {
        let w = World()
        w.workspaces.failVerify.withLock { $0 = true }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        #expect(!w.log.has("vms.start"))
        #expect(!w.log.has("workspaces.build"))
        let run = try #require(w.onlyRun)
        #expect(run.state == .failed)
        #expect(w.records.failure(run.id)?.contains("link") == true)
        #expect(w.log.has("share.close"))
        w.expectClean(keptWorkspace: false)
    }

    @Test func agentExitedBeforeReadyFailsTheRun() async throws {
        let w = World()
        w.vms.script.withLock { $0.answer = .exitedFirst }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        let run = try #require(w.onlyRun)
        #expect(run.state == .failed)
        #expect(w.records.failure(run.id)?.contains("agentExited before it was ready") == true)
        #expect(!w.log.has("send.startAgent"))
        w.expectClean(keptWorkspace: false)
    }

    @Test func secondReadyFailsTheRun() async throws {
        let w = World()
        w.vms.script.withLock { $0.answer = .readyTwice }
        // The second `ready` arrives while the agent runs, or before it starts: either way the
        // run must end Failed and clean, never hang.
        let started = try? await w.startRunning()
        if let started { _ = await w.coordinator.end(of: started.runId) }
        let run = try #require(w.onlyRun)
        #expect(run.state == .failed)
        #expect(w.records.failure(run.id)?.contains("ready") == true)
        #expect(w.entries("vms").isEmpty)
        #expect(await w.coordinator.activeRuns.isEmpty)
    }

    @Test func guestThatNeverAnswersConfigureRunFailsTheRun() async throws {
        let w = World()
        w.vms.script.withLock { $0.answer = .silent }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        let run = try #require(w.onlyRun)
        #expect(run.state == .failed)
        #expect(w.records.failure(run.id)?.contains("did not answer configureRun") == true)
        w.expectClean(keptWorkspace: false)
    }

    @Test func guestStatusInPlaceOfReadyFailsTheRunWithItsMessage() async throws {
        let w = World()
        w.vms.script.withLock { $0.answer = .status("mount failed") }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        #expect(w.records.failure(try #require(w.onlyRun).id)?.contains("mount failed") == true)
        w.expectClean(keptWorkspace: false)
    }

    @Test func vmThatStopsWhileTheRunStartsFailsTheRunAtOnce() async throws {
        let w = World()
        w.vms.script.withLock { $0.helloAtOnce = false }
        let task = Task { try await w.startRunning() }
        while w.vms.firstVM == nil { try await Task.sleep(for: .milliseconds(5)) }
        while !w.log.has("channels.waitForHello") { try await Task.sleep(for: .milliseconds(5)) }
        w.vms.halt(try #require(w.vms.firstVM))
        await #expect(throws: AviaryError.self) { try await task.value }
        let run = try #require(w.onlyRun)
        #expect(run.state == .failed)
        // Two reports race: the closed channels ("The VM has stopped or ...") and the VM's own
        // stop ("The VM stopped before the agent was ready."). Either names the stop.
        let reason = w.records.failure(run.id) ?? ""
        #expect(reason.contains("VM has stopped") || reason.contains("VM stopped before"))
        w.expectClean(keptWorkspace: false)
    }

    @Test func vmThatStopsWhileTheAgentRunsFailsTheRunAndKeepsTheWorkspace() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.vms.halt(try #require(w.vms.firstVM))
        let end = await w.coordinator.end(of: started.runId)
        #expect(end == .failed("The VM stopped while the agent was running."))
        #expect(w.records.run(started.runId)?.state == .failed)
        w.expectClean(keptWorkspace: true)
    }

    @Test func guestThatFloodsTheControlChannelFailsTheRun() async throws {
        let w = World()
        w.vms.script.withLock { $0.helloAtOnce = false }
        w.vms.onStart.withLock { slot in
            slot = { channels in
                // Nobody reads while the run waits for hello: the cap must cut this off.
                for step in 0..<(RunInbox.guestLimit + 20) {
                    channels.post(.status(GuestStatus(state: "noise \(step)")))
                }
            }
        }
        await #expect(throws: AviaryError.self) { try await w.startRunning() }
        let run = try #require(w.onlyRun)
        #expect(run.state == .failed)
        #expect(w.records.failure(run.id)?.contains("too many control messages") == true)
        w.expectClean(keptWorkspace: false)
    }

    @Test func unexpectedMessageWhileTheAgentRunsFailsTheRun() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.vms.firstChannels?.post(
            .manifest(GuestManifest(packages: [], runtimeVersions: [], setuidFiles: [])))
        let end = await w.coordinator.end(of: started.runId)
        guard case .failed(let reason) = end else {
            Issue.record("expected Failed, got \(String(describing: end))")
            return
        }
        #expect(reason.contains("manifest"))
        w.expectClean(keptWorkspace: true)
    }

    @Test func relayFailureFailsTheRunWithItsReason() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.relays.handlers.withLock { $0 }?.failed("The client sent a frame the relay refuses.")
        let end = await w.coordinator.end(of: started.runId)
        #expect(end == .failed("The client sent a frame the relay refuses."))
        w.expectClean(keptWorkspace: true)
    }

    @Test func workspaceThatCannotBeMovedOutFailsAnOtherwiseCompletedRun() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.workspaces.failFinish.withLock {
            $0 = AviaryError(.shareRefused, message: "The workspace is a link now.")
        }
        w.agentExits()
        let end = await w.coordinator.end(of: started.runId)
        guard case .failed(let reason) = end else {
            Issue.record("expected Failed, got \(String(describing: end))")
            return
        }
        #expect(reason.contains("link"))
        // The work is still in the VM's share, so the VM folder stays for the sweep.
        #expect(w.entries("vms").count == 1)
    }

    @Test func noResponseIsReportedAndTheRunKeepsWaitingForHello() async throws {
        let w = World(helloReport: .milliseconds(50))
        w.vms.script.withLock { $0.helloAtOnce = false }
        let task = Task { try await w.startRunning() }
        while !w.progressLines.contains(GuestChannels.noResponseMessage) {
            try await Task.sleep(for: .milliseconds(5))
        }
        // The report alone does not end the run.
        #expect(w.onlyRun?.state == .starting)
        w.vms.firstChannels?.sayHello()
        let started = try await task.value
        #expect(w.records.run(started.runId)?.state == .running)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    // MARK: Trust boundary: the request

    @Test func variablesOtherThanTheTerminalOnesNeverReachTheGuest() async throws {
        let w = World()
        let request = w.request(environment: [
            "TERM": "xterm", "COLORTERM": "truecolor", "LANG": "C", "LC_ALL": "C",
            "LD_PRELOAD": "/evil.so", "DYLD_INSERT_LIBRARIES": "/evil", "PATH": "/evil",
            "AWS_SECRET_ACCESS_KEY": "secret",
        ])
        let started = try await w.coordinator.start(request)
        guard case .configureRun(let configure)? = w.vms.firstChannels?.sent.first else {
            Issue.record("no configureRun")
            return
        }
        #expect(configure.environment["LD_PRELOAD"] == nil)
        #expect(configure.environment["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(configure.environment["PATH"] == nil)
        #expect(configure.environment["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(configure.environment["LC_ALL"] == "C")
        #expect(configure.environment["COLORTERM"] == "truecolor")
        #expect(configure.environment["AGENT_VAR"] == "1")
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test(
        "A working folder outside the project is refused before a run exists",
        arguments: [
            "/Users/test/other", "/Users/test/proj/../other", "/Users/test/proj2",
            "/Users/test", "sub", "/Users/test/proj/./x",
        ])
    func workingFolderOutsideTheProjectIsRefused(folder: String) async {
        let w = World()
        await #expect(throws: AviaryError.self) {
            try await w.coordinator.start(w.request(workingFolder: folder))
        }
        #expect(w.records.runs.isEmpty)
        #expect(!w.log.has("vms.start"))
    }

    @Test func workingFolderBelowTheProjectIsMovedToTheMountPath() throws {
        // A link in the client's root: both paths resolve to the real project root.
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-wf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let real = base.appendingPathComponent("real/proj/a/b")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: base.appendingPathComponent("real/proj"))
        let mount = base.appendingPathComponent("real/proj").path
        let resolved = String(cString: try #require(realpath(mount, nil)))
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: link.path,
            workingFolder: link.path + "/a/b")
        #expect(try RunCoordinator.workingFolder(request, mount: resolved) == resolved + "/a/b")
        // A link that leaves the project is refused.
        let out = base.appendingPathComponent("real/proj/escape")
        try FileManager.default.createSymbolicLink(
            at: out, withDestinationURL: base.appendingPathComponent("real"))
        let escaping = StartRunRequest(
            agentId: "claude-code", projectRoot: link.path, workingFolder: out.path)
        #expect(throws: AviaryError.self) {
            try RunCoordinator.workingFolder(escaping, mount: resolved)
        }
    }

    @Test func workingFolderIsTakenAgainstTheResolvedProjectRoot() throws {
        // The client sent the package folder; the daemon's project root is the folder above.
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/r/pkg", workingFolder: "/r/pkg/src")
        #expect(try RunCoordinator.workingFolder(request, mount: "/r") == "/r/pkg/src")
    }

    @Test func modesThisVersionDoesNotHaveAreRefused() async {
        // Direct mount is built: RunDirectMountTests has it.
        let w = World()
        var root = w.request()
        root.guestUser = .root
        var automatic = w.request()
        automatic.changeApply = .automatic
        for request in [root, automatic] {
            await #expect(throws: AviaryError.self) { try await w.coordinator.start(request) }
        }
        w.config.set(FrozenRunConfig(guestUser: .root))
        await #expect(throws: AviaryError.self) { try await w.coordinator.start(w.request()) }
        #expect(w.records.runs.isEmpty)
        #expect(!w.log.has("vms.start"))
    }
}

/// The places a run can fail between the request and the running agent.
enum FailurePoint: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case projectRootRefused, vmStart, workspaceBuild, helloChannelClosed, configureRunSend,
        startAgentSend

    var testDescription: String { rawValue }

    var reason: String {
        switch self {
        case .projectRootRefused: "root is a mount point"
        case .vmStart: "disk could not be cloned"
        case .workspaceBuild: "more than 5 GB"
        case .helloChannelClosed: "guest channels are closed"
        case .configureRunSend: "refused configureRun"
        case .startAgentSend: "refused startAgent"
        }
    }

    func arm(_ w: World) {
        switch self {
        case .projectRootRefused:
            // The early check passes; the refusal comes when the VM's share is opened.
            w.workspaces.failOpenFromCall.withLock { $0 = 2 }
            w.workspaces.failOpen.withLock {
                $0 = AviaryError(.shareRefused, message: "The root is a mount point.")
            }
        case .vmStart:
            w.vms.failStart.withLock {
                $0 = AviaryError(.internal, message: "The disk could not be cloned.")
            }
        case .workspaceBuild:
            w.workspaces.failBuild.withLock {
                $0 = AviaryError(.capacity, message: "The project is more than 5 GB.")
            }
        case .helloChannelClosed:
            w.vms.script.withLock { $0.helloAtOnce = false }
            w.vms.onStart.withLock { slot in slot = { channels in channels.close() } }
        case .configureRunSend:
            w.vms.onStart.withLock { slot in
                slot = { channels in channels.failSend.withLock { $0 = "configureRun" } }
            }
        case .startAgentSend:
            w.vms.onStart.withLock { slot in
                slot = { channels in channels.failSend.withLock { $0 = "startAgent" } }
            }
        }
    }
}
