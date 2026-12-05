import AviaryKit
import AviaryWorkspace
import Foundation
import Testing

@testable import AviaryRuns

/// Restore and save of the agent's state in a run (plan ruling T15, M2b task 17).
@Suite struct RunStateTests {
    static let persist = ["~/.claude"]

    static func frames(_ text: String, path: String = ".claude/a") -> [BulkFrame] {
        let bytes = Array(text.utf8)
        return [
            .file(path: path, mode: 0o600, size: bytes.count), .data(bytes),
            .end(files: 1, bytes: bytes.count, skipped: 0),
        ]
    }

    static func stored(_ w: World) -> URL {
        w.root.appendingPathComponent("data/projects/proj-abc123/agent-state/claude-code/state.bin")
    }

    static func storedBytes(_ w: World) -> Data? { try? Data(contentsOf: stored(w)) }

    /// A run that saves `text` and ends with `code`.
    static func runAndSave(_ w: World, _ text: String, code: Int = 0) async throws -> RunEnd? {
        w.vms.script.withLock { $0.collectFrames = frames(text) }
        let started = try await w.startRunning()
        w.agentExits(code: code)
        return await w.coordinator.end(of: started.runId)
    }

    static func waitFor(_ w: World, _ line: String) async {
        // The bound only ends a test that hangs; a loaded machine must not fail the wait.
        for _ in 0..<12_000 where !w.log.has(line) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aSaveStoresTheStateAndTheNextRunRestoresItWithTheBannerLine() async throws {
        let w = World(persist: Self.persist)
        let end = try await Self.runAndSave(w, "first", code: 3)
        #expect(end == .completed(code: 3, signal: 0))
        #expect(Self.storedBytes(w) != nil)
        let first = try #require(w.vms.firstChannels)
        #expect(first.bulkOpens == [.fromGuest])
        // Nothing was stored, so nothing was restored, and the banner says nothing of it.
        let firstRun = try #require(w.onlyRun?.id)
        let firstBanner = await w.coordinator.banner(for: firstRun) ?? ""
        #expect(!firstBanner.contains("Saved"))
        guard case .configureRun(let configure)? = first.sent.first else {
            Issue.record("no configureRun")
            return
        }
        #expect(configure.persist == Self.persist)

        w.vms.script.withLock { $0.collectFrames = Self.frames("second") }
        let started = try await w.startRunning()
        #expect(started.banner.contains("Saved agent state restored: "))
        let secondVM = try #require(w.vms.firstVMOtherThan(first))
        let channels = try #require(w.vms.channels(secondVM))
        #expect(channels.bulkOpens.first == .toGuest)
        #expect(channels.written == Self.frames("first"))
        // The restore came after configureRun and before startAgent.
        let lines = w.log.all
        let restore = try #require(lines.lastIndex(of: "send.restoreState"))
        let start = try #require(lines.lastIndex(of: "send.startAgent"))
        #expect(restore < start)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func twoRunsOfOneProjectAtOnceKeepTheSaveThatEndsLast() async throws {
        let w = World(persist: Self.persist)
        w.vms.script.withLock { $0.collectFrames = Self.frames("one") }
        let one = try await w.startRunning()
        let oneVM = try #require(w.vms.firstVM)
        w.vms.script.withLock { $0.collectFrames = Self.frames("two-two") }
        let two = try await w.startRunning()
        // Run two ends first, then run one: run one's save is the one kept.
        w.vms.channels(try #require(w.vms.otherVM(than: oneVM)))?.post(
            .agentExited(AgentExited(code: 0, signal: 0)))
        w.relays.handlers.withLock { $0 }?.exitDelivered(0, 0)
        _ = await w.coordinator.end(of: two.runId)
        w.vms.channels(oneVM)?.post(.agentExited(AgentExited(code: 0, signal: 0)))
        _ = await w.coordinator.end(of: one.runId)

        let store = try #require(w.workspaces.agentStates)
        guard
            case .ready(let snapshot) = try store.load(
                projectID: "proj-abc123", agentID: "claude-code", persist: Self.persist)
        else {
            Issue.record("no stored state")
            return
        }
        defer { snapshot.close() }
        #expect(snapshot.summary.totalBytes == 3)
    }

    @Test func noSavedStateRestoresNothingSavesNothingAndLeavesTheFile() async throws {
        let w = World(persist: Self.persist)
        _ = try await Self.runAndSave(w, "kept")
        let before = try #require(Self.storedBytes(w))
        w.vms.script.withLock { $0.collectFrames = Self.frames("other") }
        var request = w.request()
        request.noSavedState = true
        let started = try await w.coordinator.start(request) { _ in }
        #expect(!started.banner.contains("Saved agent state"))
        let vm = try #require(w.onlyRunVM(started.runId))
        let channels = try #require(w.vms.channels(vm))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(channels.bulkOpens.isEmpty)
        guard case .configureRun(let configure)? = channels.sent.first else {
            Issue.record("no configureRun")
            return
        }
        #expect(configure.persist.isEmpty)
        #expect(Self.storedBytes(w) == before)
    }

    @Test func anAgentWithoutPersistEntriesNeverOpensTheBulkChannel() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.agentExits(code: 2)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 2, signal: 0))
        #expect(w.vms.firstChannels?.bulkOpens.isEmpty == true)
        #expect(!w.log.has("bulk.open"))
    }

    @Test func aFailedRestoreStillStartsTheRunWithAWarning() async throws {
        let w = World(persist: Self.persist)
        _ = try await Self.runAndSave(w, "kept")
        w.vms.script.withLock { $0.restoreAnswer = AgentStateStatus.restoreFailed }
        let started = try await w.startRunning()
        #expect(started.warnings.contains { $0.contains("was not restored") })
        #expect(!started.banner.contains("Saved agent state restored"))
        w.agentExits(code: 4)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 4, signal: 0))
    }

    @Test func aRestoreTheGuestNeverAnswersEndsAtTheLimitAndTheLateAnswerIsDropped()
        async throws
    {
        let w = World(persist: Self.persist, stateTransfer: .milliseconds(200))
        _ = try await Self.runAndSave(w, "kept")
        w.vms.script.withLock { $0.restoreAnswer = nil }
        let started = try await w.startRunning()
        #expect(started.warnings.contains { $0.contains("did not finish it in time") })
        let vm = try #require(w.onlyRunVM(started.runId))
        let channels = try #require(w.vms.channels(vm))
        // The guest's answer comes late: the run goes on.
        channels.post(.status(GuestStatus(state: AgentStateStatus.restoreFailed)))
        try await Task.sleep(for: .milliseconds(50))
        w.agentExits(code: 5)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 5, signal: 0))
    }

    @Test func aBulkChannelThatCannotOpenStillStartsTheRun() async throws {
        let w = World(persist: Self.persist)
        _ = try await Self.runAndSave(w, "kept")
        let before = Self.storedBytes(w)
        w.vms.script.withLock { $0.failOpenBulk = true }
        let started = try await w.startRunning()
        #expect(started.warnings.contains { $0.contains("was not restored") })
        w.agentExits(code: 1)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 1, signal: 0))
        #expect(Self.storedBytes(w) == before)
    }

    @Test func aSaveThatPassesTheLimitKeepsTheExitCodeAndTheOldState() async throws {
        let w = World(persist: Self.persist, stateTransfer: .milliseconds(200))
        _ = try await Self.runAndSave(w, "kept")
        let before = try #require(Self.storedBytes(w))
        w.vms.script.withLock {
            $0.collectFrames = Self.frames("never")
            $0.collectAnswer = nil
        }
        let started = try await w.startRunning()
        w.agentExits(code: 7)
        let end = await w.coordinator.end(of: started.runId)
        #expect(end == .completed(code: 7, signal: 0))
        #expect(w.records.run(started.runId)?.exitCode == 7)
        #expect(Self.storedBytes(w) == before)
        let line = try #require(await w.coordinator.resultLine(for: started.runId))
        #expect(line.contains("was not saved (the guest did not finish it in time)"))
        // Ruling T16, C-16: the note goes to the daemon log and the run's notes, not progress.
        #expect(w.daemonLogLines.contains { $0.contains("was not saved") })
        #expect(await w.coordinator.notes(for: started.runId).contains { $0.contains("not saved") })
        // No temporary file is left behind.
        let folder = Self.stored(w).deletingLastPathComponent().path
        let names = try FileManager.default.contentsOfDirectory(atPath: folder)
        #expect(names == ["state.bin"])
    }

    @Test func aSaveIsTriedAfterAStop() async throws {
        let w = World(persist: Self.persist)
        w.vms.script.withLock { $0.collectFrames = Self.frames("stopped") }
        let started = try await w.startRunning()
        try await w.coordinator.stop(started.runId)
        #expect(await w.coordinator.end(of: started.runId) == .interrupted(.stopped))
        #expect(w.log.has("send.collectState"))
        #expect(Self.storedBytes(w) != nil)
    }

    @Test func aStopDuringTheSaveWaitsForItAndKeepsTheEnd() async throws {
        let w = World(persist: Self.persist, stateTransfer: .milliseconds(300))
        w.vms.script.withLock { $0.collectAnswer = nil }
        let started = try await w.startRunning()
        w.agentExits(code: 6)
        await Self.waitFor(w, "send.collectState")
        try await w.coordinator.stop(started.runId)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 6, signal: 0))
        #expect(Self.storedBytes(w) == nil)
    }

    @Test func aGuestThatIsGoneDuringTheSaveEndsItWithAWarning() async throws {
        let w = World(persist: Self.persist)
        w.vms.script.withLock { $0.collectAnswer = nil }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        await Self.waitFor(w, "send.collectState")
        let vm = try #require(w.onlyRunVM(started.runId))
        w.vms.halt(vm)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 0, signal: 0))
        #expect(Self.storedBytes(w) == nil)
        let line = try #require(await w.coordinator.resultLine(for: started.runId))
        #expect(line.contains("the VM stopped"))
    }

    @Test func aRunWhoseVMStoppedSkipsTheSave() async throws {
        let w = World(persist: Self.persist)
        let started = try await w.startRunning()
        let vm = try #require(w.onlyRunVM(started.runId))
        w.vms.halt(vm)
        _ = await w.coordinator.end(of: started.runId)
        #expect(!w.log.has("send.collectState"))
        #expect(Self.storedBytes(w) == nil)
    }

    @Test func aRecordOutsideThePersistEntriesIsNotStored() async throws {
        let w = World(persist: Self.persist)
        _ = try await Self.runAndSave(w, "kept")
        let before = try #require(Self.storedBytes(w))
        w.vms.script.withLock { $0.collectFrames = Self.frames("evil", path: ".ssh/id_ed25519") }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 0, signal: 0))
        #expect(Self.storedBytes(w) == before)
        #expect(
            await w.coordinator.resultLine(for: started.runId)?.contains("was not saved") == true)
    }

    @Test func aSaveTheGuestRefusesLeavesTheOldState() async throws {
        let w = World(persist: Self.persist)
        _ = try await Self.runAndSave(w, "kept")
        let before = try #require(Self.storedBytes(w))
        w.vms.script.withLock { $0.collectAnswer = "refused" }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(Self.storedBytes(w) == before)
        #expect(await w.coordinator.resultLine(for: started.runId)?.contains("refused") == true)
    }
}

extension FakeVMHost {
    func firstVMOtherThan(_ channels: FakeChannels) -> VMID? {
        allVMs.first { self.channels($0) !== channels }
    }

    func otherVM(than vm: VMID) -> VMID? { allVMs.first { $0 != vm } }
}

extension World {
    func onlyRunVM(_ id: RunID) -> VMID? { records.run(id)?.vmId }
}
