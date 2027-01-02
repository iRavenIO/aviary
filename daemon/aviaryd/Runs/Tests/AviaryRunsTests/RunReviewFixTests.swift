import AviaryImages
import AviaryKit
import AviaryTelemetry
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

/// Faults of the run coordinator, one test for each.
@Suite struct RunReviewFixTests {
    private func seed(_ w: World, _ state: RunState, vm: VMID?) -> Run {
        let run = Run(
            id: RunID(generator: ULIDGenerator()), projectId: "proj-abc123",
            agentId: "claude-code", vmId: vm, state: state, cwd: World.projectPath,
            profile: "strict", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist)
        w.records.seed(run)
        return run
    }

    private func makeFolder(_ w: World, _ path: String) throws {
        try FileManager.default.createDirectory(
            at: w.root.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    // MARK: Recovery after a crash between the steps of the end

    @Test("A workspace that was moved out is kept at every crash point", arguments: 0..<3)
    func recoveryKeepsAMovedWorkspace(point: Int) async throws {
        let w = World()
        let vm = VMID(number: 9) ?? "vm-9"
        let run = seed(w, .running, vm: vm)
        // The move happened; the crash came before the VM folder was deleted (0), after it
        // (1), or the repeat of the move itself fails (2).
        try makeFolder(w, "runs/\(run.id.rawValue)/workspace")
        if point != 1 { try makeFolder(w, "vms/\(vm.rawValue)/share") }
        if point == 2 {
            w.workspaces.failFinish.withLock { $0 = AviaryError(.internal, message: "gone") }
        }
        let changed = try await w.coordinator.recover()
        #expect(changed == [run.id])
        #expect(w.entries("runs/\(run.id.rawValue)").contains("workspace"))
        #expect(w.entries("vms").isEmpty)
        #expect(w.records.run(run.id)?.state == .interrupted)
    }

    @Test func recoveryKeepsTheShareWhenTheWorkspaceCannotBeMoved() async throws {
        let w = World()
        let vm = VMID(number: 9) ?? "vm-9"
        let run = seed(w, .running, vm: vm)
        try makeFolder(w, "vms/\(vm.rawValue)/share/workspace")
        w.workspaces.failFinish.withLock { $0 = AviaryError(.internal, message: "busy") }
        try await w.coordinator.recover()
        // The work is still in the VM's share, for the sweep.
        #expect(w.entries("vms/\(vm.rawValue)/share").contains("workspace"))
        #expect(w.records.run(run.id)?.state == .interrupted)
    }

    @Test func oneFailedRecoveryDoesNotStopTheOthers() async throws {
        let w = World()
        let bad = seed(w, .starting, vm: nil)
        let good = seed(w, .queued, vm: nil)
        w.records.failMove.withLock { $0 = [bad.id] }
        await #expect(throws: AviaryError.self) { try await w.coordinator.recover() }
        #expect(w.records.run(good.id)?.state == .interrupted)
    }

    @Test func failedWorkspaceMoveKeepsTheVMFolderAndTheExitCode() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.workspaces.failFinish.withLock { $0 = AviaryError(.shareRefused, message: "link") }
        w.agentExits(code: 5)
        _ = await w.coordinator.end(of: started.runId)
        let run = try #require(w.records.run(started.runId))
        #expect(run.state == .failed)
        #expect(run.exitCode == 5)
        #expect(w.entries("vms").count == 1)
    }

    // MARK: The relay owns the only other end of the client's socket

    @Test func clientCloseIsSeenThroughTheRealSocketPair() async throws {
        let w = World()
        w.relays.real.withLock { $0 = LiveRunRelays() }
        // The API sends the client a duplicate of the descriptor and drops its own handle.
        // Nothing else in the daemon may hold the end, or the client's close is never seen.
        var launch: RunLaunch? = try await w.startRunning()
        let runId = try #require(launch?.runId)
        let client = dup(try #require(launch?.terminal?.fileDescriptor))
        launch = nil
        close(client)
        // The close ends nothing; the run goes on. The close is seen when the leg's place is
        // free again: the limit is 4, so 4 more terminals attach only once the first one is gone.
        // Poll, so a daemon that never sees the close fails the test instead of hanging it.
        var extra: [FileHandle] = []
        for _ in 0..<100 {
            do {
                for _ in 0..<TerminalFanOut.terminalLimit {
                    extra.append(try await w.coordinator.attach(runId))
                }
                break
            } catch {
                extra.removeAll()  // before the wait, or the next round counts them too
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(
            extra.count == TerminalFanOut.terminalLimit, "the daemon never saw the close")
        #expect(await w.coordinator.activeRuns == [runId])
        extra.removeAll()
        w.agentExits()
        #expect(await w.coordinator.end(of: runId) == .completed(code: 0, signal: 0))
    }

    // MARK: The image is chosen once, with the pin, and stored before the VM starts

    @Test func imageSettingsAreFrozenAndPassedOn() async throws {
        let w = World()
        let frozen = RunImageSettings(maxAgeDays: 3, pinnedVersion: 2)
        w.config.set(FrozenRunConfig(image: frozen, configHash: "h"))
        w.images.decide(.wait(startBuild: true, reason: "building"))
        let started = try await w.startRunning()
        w.config.set(FrozenRunConfig(image: RunImageSettings(maxAgeDays: 99), configHash: "h2"))
        #expect(w.images.chooseSettings.withLock { $0 } == [frozen])
        #expect(w.images.buildSettings.withLock { $0 } == [frozen])
        let setImage = try #require(w.log.index(of: "records.setImage"))
        let start = try #require(w.log.index(of: "vms.start"))
        #expect(setImage < start)
        #expect(w.records.run(started.runId)?.imageVersion == 4)
        w.agentExits()
    }

    // MARK: Sizes

    @Test(
        "A size out of range is refused, never trapped",
        arguments: [
            "99999999999999999999GB", "18446744073709551615MB", "0GB", "1000000GB", "big", "GB",
            "-4GB", "+4GB", "8 TB",
        ])
    func badMemoryIsRefused(text: String) {
        let error = #expect(throws: AviaryError.self) {
            try LiveRunConfigResolver.bytes(of: text, limit: 64 << 30)
        }
        #expect(error?.code == .configInvalid)
    }

    @Test func goodMemoryIsParsed() throws {
        #expect(try LiveRunConfigResolver.bytes(of: "20 MB", limit: 64 << 30) == 20 << 20)
        #expect(try LiveRunConfigResolver.bytes(of: "8GB", limit: 64 << 30) == 8 << 30)
        #expect(try LiveRunConfigResolver.bytes(of: "2 GiB", limit: 64 << 30) == 2 << 30)
        #expect(try LiveRunConfigResolver.bytes(of: nil, limit: 64 << 30) == nil)
    }

    // MARK: The error kind reaches the client

    @Test func lowDiskReachesTheClientAsCapacity() async throws {
        let w = World()
        w.free.withLock { $0 = 1 << 30 }
        let error = await #expect(throws: AviaryError.self) { try await w.startRunning() }
        #expect(error?.code == .capacity)
    }

    @Test func buildFailureKeepsItsKind() async throws {
        let w = World()
        w.workspaces.failBuild.withLock { $0 = AviaryError(.capacity, message: "too big") }
        let error = await #expect(throws: AviaryError.self) { try await w.startRunning() }
        #expect(error?.code == .capacity)
    }

    // MARK: The banner says the network the VM has

    @Test func bannerNamesTheNetworkOfThisBuild() async throws {
        let none = World(network: .none)
        let a = try await none.startRunning()
        #expect(await none.coordinator.banner(for: a.runId)?.contains("no network") == true)
        none.agentExits()
        let relay = World(network: .developmentRelay)
        let b = try await relay.startRunning()
        let banner = try #require(await relay.coordinator.banner(for: b.runId))
        #expect(banner.contains("development relay, no policy"))
        #expect(!banner.contains("allowlist"))
        relay.agentExits()
    }

    // MARK: The catalog uses launch.argv

    @Test func catalogUsesLaunchArgvWhenThereIsOne() throws {
        let install = AgentDefinition.Install(script: "x ${version}", version: "1.2.3", verify: "v")
        let plain = AgentDefinition(id: "a", name: "A", command: "claude", install: install)
        let shell = AgentDefinition(
            id: "a", name: "A", command: "claude", install: install,
            launch: .init(argv: ["/bin/bash", "-l"]))
        #expect(
            try DefinitionAgentCatalog(load: { _ in plain }, rules: { BuiltInRulesTests.shipped })
                .launch(agentId: "a").argv == ["claude"]
        )
        #expect(
            try DefinitionAgentCatalog(load: { _ in shell }, rules: { BuiltInRulesTests.shipped })
                .launch(agentId: "a").argv
                == ["/bin/bash", "-l"])
    }

    // MARK: A refused project root writes nothing

    @Test func aRefusedProjectRootIsRefusedBeforeAnyProjectOrRow() async throws {
        let w = World()
        w.workspaces.failOpen.withLock {
            $0 = AviaryError(.shareRefused, message: "The root is the root folder.")
        }
        let error = await #expect(throws: AviaryError.self) {
            try await w.coordinator.start(w.request())
        }
        #expect(error?.code == .shareRefused)
        // No project was created, no run row was written, no folder was made.
        #expect(!w.log.has("projects.create"))
        #expect(w.records.runs.isEmpty)
        #expect(w.entries("runs").isEmpty)
        #expect(w.entries("vms").isEmpty)
        #expect(w.images.chooseSettings.withLock { $0.isEmpty })
    }
}

@Suite struct VMLocalFolderListTests {
    @Test func aPathTheGuestWouldRefuseIsLeftOut() {
        let long = String(repeating: "x", count: 513)
        let list = LiveRunWorkspaces.vmLocalFolders(
            names: ["node_modules", "bad\tname", ""], skipped: [long, "a\u{1}b/venv", "ok/venv"])
        #expect(list == ["node_modules", "ok/venv"])
    }

    @Test func configuredNamesComeFirstThenTheFoldersTheWalkLeftOut() {
        let list = LiveRunWorkspaces.vmLocalFolders(
            names: ["node_modules", "target"],
            skipped: ["node_modules", "packages/a/node_modules"])
        #expect(list == ["node_modules", "target", "packages/a/node_modules"])
    }

    @Test func aProjectWithNoSuchFolderStillSendsTheNames() {
        #expect(
            LiveRunWorkspaces.vmLocalFolders(names: ["node_modules"], skipped: []) == [
                "node_modules"
            ])
    }

    @Test func theListStopsAtTheGuestLimit() {
        let skipped = (0..<200).map { "p\($0)/node_modules" }
        let list = LiveRunWorkspaces.vmLocalFolders(names: ["node_modules"], skipped: skipped)
        #expect(list.count == GuestLimits.vmLocalFolders && list.first == "node_modules")
    }
}
