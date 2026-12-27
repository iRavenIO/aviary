import AviaryImages
import AviaryKit
import AviaryWorkspace
import Foundation
import Testing

@testable import AviaryRuns

/// Restore and save of the agent's state in a run.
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

    static func frames(
        _ files: [(path: String, text: String)], skipped: Int = 0
    ) -> [BulkFrame] {
        files.flatMap { file -> [BulkFrame] in
            let bytes = Array(file.text.utf8)
            return [.file(path: file.path, mode: 0o600, size: bytes.count), .data(bytes)]
        } + [
            .end(
                files: files.count, bytes: files.reduce(0) { $0 + $1.text.utf8.count },
                skipped: skipped)
        ]
    }

    /// The files a restore sent to the guest.
    static func files(_ frames: [BulkFrame]) -> [String: String] {
        var out: [String: String] = [:]
        var path = ""
        for frame in frames {
            switch frame {
            case .file(let name, _, _):
                path = name
                out[path] = ""
            case .data(let bytes): out[path, default: ""] += String(decoding: bytes, as: UTF8.self)
            case .end, .abort: break
            }
        }
        return out
    }

    static let memoryContext = AgentDefinition.Context(files: [
        AgentContextFile(
            id: "auto-memory", title: "Memory", base: .home, path: ".claude/projects", folder: true)
    ])

    /// Before, the save that ended last replaced the other run's memory and conversation.
    @Test func twoRunsOfOneProjectAtOnceBothKeepTheirMemoryAndConversation() async throws {
        let w = World(persist: Self.persist, context: Self.memoryContext)
        let folder = ".claude/projects/web/"
        let base = [(folder + "memory/shared.md", "one\ntwo\nthree\n")]
        w.vms.script.withLock { $0.collectFrames = Self.frames(base) }
        let seed = try await w.startRunning()
        w.agentExits()
        _ = await w.coordinator.end(of: seed.runId)

        w.vms.script.withLock {
            $0.collectFrames = Self.frames([
                (folder + "memory/shared.md", "ONE\ntwo\nthree\n"),
                (folder + "memory/a.md", "from a\n"), (folder + "a.jsonl", "{\"a\":1}\n"),
            ])
        }
        let one = try await w.startRunning()
        let oneVM = try #require(w.onlyRunVM(one.runId))
        w.vms.script.withLock {
            $0.collectFrames = Self.frames([
                (folder + "memory/shared.md", "one\ntwo\nTHREE\n"),
                (folder + "memory/b.md", "from b\n"), (folder + "b.jsonl", "{\"b\":1}\n"),
            ])
        }
        let two = try await w.startRunning()
        let twoVM = try #require(w.onlyRunVM(two.runId))
        // Run two ends first, then run one.
        w.vms.channels(twoVM)?.post(.agentExited(AgentExited(code: 0, signal: 0)))
        w.relays.handlers.withLock { $0 }?.exitDelivered(0, 0)
        _ = await w.coordinator.end(of: two.runId)
        w.vms.channels(oneVM)?.post(.agentExited(AgentExited(code: 0, signal: 0)))
        _ = await w.coordinator.end(of: one.runId)

        let three = try await w.startRunning()
        let threeVM = try #require(w.onlyRunVM(three.runId))
        let given = Self.files(try #require(w.vms.channels(threeVM)).written)
        w.agentExits()
        _ = await w.coordinator.end(of: three.runId)
        #expect(
            given == [
                folder + "memory/shared.md": "ONE\ntwo\nTHREE\n",
                folder + "memory/a.md": "from a\n", folder + "a.jsonl": "{\"a\":1}\n",
                folder + "memory/b.md": "from b\n", folder + "b.jsonl": "{\"b\":1}\n",
            ])
    }

    /// The guest says how many files it left out; with one, a missing file is not a deleted one.
    @Test func aFileTheGuestLeftOutStaysStored() async throws {
        let w = World(persist: Self.persist, context: Self.memoryContext)
        let folder = ".claude/projects/web/memory/"
        let frames = [
            Self.frames([(folder + "a.md", "a\n"), (folder + "b.md", "b\n")]),
            Self.frames([(folder + "a.md", "a\n")], skipped: 1),
        ]
        for part in frames {
            w.vms.script.withLock { $0.collectFrames = part }
            let run = try await w.startRunning()
            w.agentExits()
            _ = await w.coordinator.end(of: run.runId)
        }
        let last = try await w.startRunning()
        let vm = try #require(w.onlyRunVM(last.runId))
        let given = Self.files(try #require(w.vms.channels(vm)).written)
        w.agentExits()
        _ = await w.coordinator.end(of: last.runId)
        #expect(given == [folder + "a.md": "a\n", folder + "b.md": "b\n"])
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
        // The limit passes only when the test lets it go, never by the clock.
        let (w, gate) = RunStateReviewTests.gatedWorld()
        _ = try await Self.runAndSave(w, "kept")
        w.vms.script.withLock { $0.restoreAnswer = nil }
        let limit = RunStateReviewTests.passTheRestoreLimit(w, gate)
        let started = try await w.startRunning()
        await limit.value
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
        let (w, gate) = RunStateReviewTests.gatedWorld()
        _ = try await Self.runAndSave(w, "kept")
        let before = try #require(Self.storedBytes(w))
        w.vms.script.withLock {
            $0.collectFrames = Self.frames("never")
            $0.collectAnswer = nil
        }
        // Sleeper 0 is the first run's save, 1 the second run's restore (answered), 2 its save.
        gate.release(0)
        let started = try await w.startRunning()
        gate.release(1)
        w.agentExits(code: 7)
        let limit = Task {
            await Self.waitFor(w, "send.collectState")
            await gate.waitFor(3)
            gate.release(2)
        }
        defer { limit.cancel() }
        let end = await w.coordinator.end(of: started.runId)
        #expect(end == .completed(code: 7, signal: 0))
        #expect(w.records.run(started.runId)?.exitCode == 7)
        #expect(Self.storedBytes(w) == before)
        let line = try #require(await w.coordinator.resultLine(for: started.runId))
        #expect(line.contains("was not saved (the guest did not finish it in time)"))
        // The note goes to the daemon log and the run's notes, not progress.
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
        let (w, gate) = RunStateReviewTests.gatedWorld()
        w.vms.script.withLock { $0.collectAnswer = nil }
        let started = try await w.startRunning()
        w.agentExits(code: 6)
        await Self.waitFor(w, "send.collectState")
        // The stop waits for the save, so the limit is let go while it is still waiting.
        async let stopped: Void = w.coordinator.stop(started.runId)
        await gate.waitFor(1)
        gate.release(0)
        try await stopped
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
