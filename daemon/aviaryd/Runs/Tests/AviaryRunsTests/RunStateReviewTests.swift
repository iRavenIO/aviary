import AviaryKit
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Faults of the agent's state in a run,
/// Run state changes and their guards.
@Suite struct RunStateReviewTests {
    static let persist = RunStateTests.persist

    // MARK: Restore

    /// The guest said the restore failed. This run does not save, the
    /// state is set aside as `state.bad`, and the next run starts without it and saves again.
    @Test func aRestoreTheGuestRefusedSetsTheStateAsideAndTheNextRunSaves() async throws {
        let w = World(persist: Self.persist)
        _ = try await RunStateTests.runAndSave(w, "kept")
        let before = try #require(RunStateTests.storedBytes(w))
        w.vms.script.withLock {
            $0.restoreAnswer = AgentStateStatus.restoreFailed
            $0.collectFrames = RunStateTests.frames("empty-home")
        }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        #expect(await w.coordinator.end(of: started.runId) == .completed(code: 0, signal: 0))
        let bad = RunStateTests.stored(w).deletingLastPathComponent()
            .appendingPathComponent("state.bad")
        #expect(RunStateTests.storedBytes(w) == nil)
        #expect(try Data(contentsOf: bad) == before)
        let collects = w.log.all.filter { $0 == "send.collectState" }.count
        #expect(collects == 1, "the run whose restore failed did not collect")
        let notes = await w.coordinator.notes(for: started.runId)
        #expect(notes.contains { $0.contains("set aside as state.bad") })
        #expect(notes.contains { $0.contains("The next run starts without a saved state") })
        #expect(notes.contains { $0.contains("not saved because its restore did not succeed") })
        #expect(!notes.contains { $0.contains("The earlier state was kept.") })
        #expect(w.daemonLogLines.contains { $0.contains("set aside as state.bad") })

        // The next run has no state to restore, and saves again.
        let restores = w.log.all.filter { $0 == "send.restoreState" }.count
        _ = try await RunStateTests.runAndSave(w, "fresh")
        #expect(w.log.all.filter { $0 == "send.restoreState" }.count == restores)
        #expect(w.log.all.filter { $0 == "send.collectState" }.count == 2)
        #expect(RunStateTests.storedBytes(w) != nil)
    }

    /// Negative: a channel that fails during the restore is not the
    /// guest's word. The state stays as `state.bin` and nothing is set aside.
    @Test func aChannelFailureDuringTheRestoreKeepsTheState() async throws {
        let w = World(persist: Self.persist)
        _ = try await RunStateTests.runAndSave(w, "kept")
        let before = try #require(RunStateTests.storedBytes(w))
        w.vms.script.withLock {
            $0.failOpenBulk = true
            $0.collectFrames = RunStateTests.frames("other")
        }
        let started = try await w.startRunning()
        w.vms.script.withLock { $0.failOpenBulk = false }
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(RunStateTests.storedBytes(w) == before)
        let folder = RunStateTests.stored(w).deletingLastPathComponent().path
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["state.bin"])
        let notes = await w.coordinator.notes(for: started.runId)
        #expect(notes.contains { $0.contains("The earlier state was kept.") })
        #expect(!notes.contains { $0.contains("state.bad") })
    }

    /// Negative: a guest that does not answer within the limit keeps the
    /// state too.
    @Test func aRestoreWithoutAnAnswerKeepsTheState() async throws {
        let (w, gate) = Self.gatedWorld()
        _ = try await RunStateTests.runAndSave(w, "kept")
        let before = try #require(RunStateTests.storedBytes(w))
        w.vms.script.withLock {
            $0.restoreAnswer = nil
            $0.collectFrames = RunStateTests.frames("half")
        }
        let limit = Self.passTheRestoreLimit(w, gate)
        let started = try await w.startRunning()
        await limit.value
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(RunStateTests.storedBytes(w) == before)
        let folder = RunStateTests.stored(w).deletingLastPathComponent().path
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["state.bin"])
    }

    /// The transfer limit of these worlds passes only when the test lets it go, never by the
    /// clock: a save on a loaded machine is never cut by it.
    static let gatedLimit: Duration = .seconds(997)

    static func gatedWorld() -> (World, SleepGate) {
        let gate = SleepGate(gated: gatedLimit)
        let w = World(
            persist: persist, stateTransfer: gatedLimit, sleep: { try await gate.sleep($0) })
        return (w, gate)
    }

    /// The limit of the second run's restore passes once its request has gone to the guest.
    /// Sleeper 0 is the first run's save, cancelled when that save ended; it is let go too.
    static func passTheRestoreLimit(_ w: World, _ gate: SleepGate) -> Task<Void, Never> {
        gate.release(0)
        return Task {
            await RunStateTests.waitFor(w, "send.restoreState")
            gate.release(1)
        }
    }

    // MARK: Save

    /// A run whose restore goes as `script` says, after a run that saved "kept". Returns the
    /// stored bytes before, the run's notes and the names in the state folder after.
    private func restoreWith(
        gated: Bool = false,
        _ script: (inout GuestScript, URL) -> Void
    ) async throws -> (before: Data, notes: [String], names: [String], w: World) {
        // A gated world's limit passes only when the test lets it go, never by the clock.
        let (w, gate) =
            gated ? Self.gatedWorld() : (World(persist: Self.persist), SleepGate(gated: .zero))
        _ = try await RunStateTests.runAndSave(w, "kept")
        let before = try #require(RunStateTests.storedBytes(w))
        w.vms.script.withLock {
            $0.collectFrames = RunStateTests.frames("other")
            script(&$0, RunStateTests.stored(w))
        }
        let limit = gated ? Self.passTheRestoreLimit(w, gate) : nil
        let started = try await w.startRunning()
        await limit?.value
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        let notes = await w.coordinator.notes(for: started.runId)
        let folder = RunStateTests.stored(w).deletingLastPathComponent().path
        let names = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        return (before, notes, names, w)
    }

    /// Negative: the connection breaks under the writer and the guest then answers
    /// restoreFailed. The host's own transfer failed, so the state stays.
    @Test func aWriterThatBreaksAndARestoreFailedKeepTheState() async throws {
        let r = try await restoreWith { script, _ in
            script.restoreBreakAt = 1
            script.restoreAnswer = AgentStateStatus.restoreFailed
        }
        #expect(r.names == ["state.bin"])
        #expect(RunStateTests.storedBytes(r.w) == r.before)
        #expect(r.notes.contains { $0.contains("The earlier state was kept.") })
        #expect(!r.notes.contains { $0.contains("state.bad") })
    }

    /// Negative: state.bin cannot be read during the restore, the feed sends an abort, and the
    /// guest answers restoreFailed. The state is not set aside.
    @Test func aReadErrorOfTheStoredFileAndARestoreFailedKeepTheState() async throws {
        let r = try await restoreWith { script, url in
            script.restoreAnswer = AgentStateStatus.restoreFailed
            script.onOpenRestore = {
                // The file changes in place after its check: the second read fails.
                guard let h = try? FileHandle(forUpdating: url) else { return }
                let end = (try? h.seekToEnd()) ?? 1
                try? h.seek(toOffset: end - 1)
                let last = (try? h.read(upToCount: 1))?.first ?? 0
                try? h.seek(toOffset: end - 1)
                try? h.write(contentsOf: Data([last ^ 0xFF]))
                try? h.close()
            }
        }
        let written = r.w.vms.allVMs.compactMap { r.w.vms.channels($0) }.flatMap(\.written)
        #expect(written.contains { if case .abort = $0 { true } else { false } })
        #expect(r.names == ["state.bin"])
        #expect(!r.notes.contains { $0.contains("state.bad") })
    }

    /// Negative: the time limit fires, the watchdog closes the channel, and the guest answers
    /// restoreFailed to that close. The time limit counts; the state stays.
    @Test func aTimeLimitThenALateRestoreFailedKeepTheState() async throws {
        let r = try await restoreWith(gated: true) { script, _ in
            script.restoreEarlyAt = 1
            script.restoreAnswer = nil
            script.restoreAnswerOnClose = AgentStateStatus.restoreFailed
        }
        #expect(r.names == ["state.bin"])
        #expect(RunStateTests.storedBytes(r.w) == r.before)
        #expect(!r.notes.contains { $0.contains("state.bad") })
    }

    /// Negative: the guest says the stream from the host was not whole. The state stays and
    /// the run gets a warning.
    @Test func aRestoreIncompleteKeepsTheState() async throws {
        let r = try await restoreWith { script, _ in
            script.restoreAnswer = AgentStateStatus.restoreIncomplete
        }
        #expect(r.names == ["state.bin"])
        #expect(RunStateTests.storedBytes(r.w) == r.before)
        #expect(r.notes.contains { $0.contains("restoreIncomplete") })
        #expect(r.notes.contains { $0.contains("The earlier state was kept.") })
    }

    /// An early restoreFailed while the writer is healthy and still sending: the guest's own
    /// work failed, so the state is set aside although the close then stops the writer.
    @Test func anEarlyRestoreFailedWithAHealthyWriterSetsTheStateAside() async throws {
        let r = try await restoreWith { script, _ in
            script.restoreEarlyAt = 1
            script.restoreAnswer = AgentStateStatus.restoreFailed
        }
        #expect(r.names == ["state.bad"])
        let bad = RunStateTests.stored(r.w).deletingLastPathComponent()
            .appendingPathComponent("state.bad")
        #expect(try Data(contentsOf: bad) == r.before)
        #expect(r.notes.contains { $0.contains("set aside as state.bad") })
    }

    /// A guest that sends the file `x/y` and then the file `x` is refused
    /// at save, and the earlier state stays.
    @Test(arguments: [[".claude/x/y", ".claude/x"], [".claude/x", ".claude/x/y"]])
    func aSaveWithAFileAboveAnotherKeepsTheEarlierState(_ paths: [String]) async throws {
        let w = World(persist: Self.persist)
        _ = try await RunStateTests.runAndSave(w, "kept")
        let before = try #require(RunStateTests.storedBytes(w))
        let frames: [BulkFrame] =
            paths.map { .file(path: $0, mode: 0o600, size: 0) }
            + [.end(files: paths.count, bytes: 0, skipped: 0)]
        w.vms.script.withLock { $0.collectFrames = frames }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(RunStateTests.storedBytes(w) == before)
        let notes = await w.coordinator.notes(for: started.runId)
        #expect(notes.contains { $0.contains("is also the folder of another file") })
    }

    /// A stopped run is `ending` while its state is saved and its record still says Running,
    /// so a terminal cut at that moment waits for the end (fault on a real VM).
    @Test func aStoppedRunIsEndingWhileItsStateIsSaved() async throws {
        let (w, gate) = Self.gatedWorld()
        w.vms.script.withLock {
            $0.collectFrames = RunStateTests.frames("slow")
            $0.collectAnswer = nil
        }
        let started = try await w.startRunning()
        let id = started.runId
        #expect(await !w.coordinator.isEnding(id))
        let stop = Task { try await w.coordinator.stop(id) }
        await RunStateTests.waitFor(w, "send.collectState")
        #expect(await w.coordinator.isEnding(id))
        #expect(w.onlyRun?.state == .running)
        await gate.waitFor(1)
        gate.release(0)
        try await stop.value
        #expect(await !w.coordinator.isEnding(id))
        #expect(w.onlyRun?.state == .interrupted)
    }

    /// A run whose agent exited by itself is `ending` during its save too.
    @Test func aRunIsEndingDuringTheSaveAfterItsAgentExited() async throws {
        let (w, gate) = Self.gatedWorld()
        w.vms.script.withLock {
            $0.collectFrames = RunStateTests.frames("slow")
            $0.collectAnswer = nil
        }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        await RunStateTests.waitFor(w, "send.collectState")
        #expect(await w.coordinator.isEnding(started.runId))
        await gate.waitFor(1)
        gate.release(0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(await !w.coordinator.isEnding(started.runId))
        #expect(await !w.coordinator.isEnding(RunID(generator: ULIDGenerator())))
    }

    /// The count of files the guest left out becomes a note.
    @Test(arguments: [0, 1, 3])
    func theSkippedCountBecomesANote(_ skipped: Int) async throws {
        let w = World(persist: Self.persist)
        let bytes = Array("s".utf8)
        w.vms.script.withLock {
            $0.collectFrames = [
                .file(path: ".claude/a", mode: 0o600, size: 1), .data(bytes),
                .end(files: 1, bytes: 1, skipped: skipped),
            ]
        }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(RunStateTests.storedBytes(w) != nil)
        let notes = await w.coordinator.notes(for: started.runId)
        let reason = " not saved (links, or files of another owner or file system)."
        switch skipped {
        case 0: #expect(notes.isEmpty)
        case 1: #expect(notes == ["1 file was" + reason])
        default: #expect(notes == ["3 files were" + reason])
        }
    }

    @Test func aRestoreThatMissesTheLimitDoesNotSave() async throws {
        let (w, gate) = Self.gatedWorld()
        _ = try await RunStateTests.runAndSave(w, "kept")
        let before = try #require(RunStateTests.storedBytes(w))
        w.vms.script.withLock {
            $0.restoreAnswer = nil
            $0.collectFrames = RunStateTests.frames("half")
        }
        let limit = Self.passTheRestoreLimit(w, gate)
        let started = try await w.startRunning()
        await limit.value
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(RunStateTests.storedBytes(w) == before)
        #expect(
            await w.coordinator.notes(for: started.runId).contains {
                $0.contains("earlier state was kept")
            })
    }

    @Test func aBulkChannelThatCannotOpenForTheRestoreDoesNotSave() async throws {
        let w = World(persist: Self.persist)
        _ = try await RunStateTests.runAndSave(w, "kept")
        let before = try #require(RunStateTests.storedBytes(w))
        w.vms.script.withLock {
            $0.failOpenBulk = true
            $0.collectFrames = RunStateTests.frames("other")
        }
        let started = try await w.startRunning()
        w.vms.script.withLock { $0.failOpenBulk = false }
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(RunStateTests.storedBytes(w) == before)
    }

    @Test func aDamagedFileSetAsideStillSaves() async throws {
        let w = World(persist: Self.persist)
        let file = RunStateTests.stored(w)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a state".utf8).write(to: file)
        w.vms.script.withLock { $0.collectFrames = RunStateTests.frames("fresh") }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        let folder = file.deletingLastPathComponent().path
        let names = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        #expect(names == ["state.bad", "state.bin"])
        let saved = try #require(RunStateTests.storedBytes(w))
        #expect(saved != Data("not a state".utf8))
        let notes = await w.coordinator.notes(for: started.runId)
        #expect(!notes.contains { $0.contains("earlier state was kept") })
    }

    @Test func noStateYetStillSaves() async throws {
        let w = World(persist: Self.persist)
        _ = try await RunStateTests.runAndSave(w, "first")
        #expect(RunStateTests.storedBytes(w) != nil)
        #expect(await w.coordinator.notes(for: try #require(w.onlyRun?.id)).isEmpty)
    }

    @Test func aGoodRestoreStillSaves() async throws {
        let w = World(persist: Self.persist)
        _ = try await RunStateTests.runAndSave(w, "one")
        let before = try #require(RunStateTests.storedBytes(w))
        _ = try await RunStateTests.runAndSave(w, "two-two")
        #expect(RunStateTests.storedBytes(w) != before)
    }

    // MARK: Run state changes and their guards

    @Test func notesAreBoundedForTheSummary() {
        let long = String(repeating: "é", count: 600)
        let notes = RunSummary.boundedNotes(Array(repeating: long, count: 20))
        #expect(notes.count == RunSummary.maxNotes)
        #expect(notes.allSatisfy { $0.utf8.count <= RunSummary.maxNoteBytes })
        #expect(notes[0].utf8.count == 512)
    }

    /// The first seven and the last note are kept, where they are added and
    /// in the summary.
    @Test func theLastNoteIsKept() {
        let all = (0..<20).map { "note \($0)" }
        let expected = (0..<7).map { "note \($0)" } + ["note 19"]
        #expect(RunSummary.boundedNotes(all) == expected)
        var added: [String] = []
        for note in all { RunCoordinator.append(note, to: &added) }
        #expect(added == expected)
        #expect(RunSummary.boundedNotes(added) == expected)
        #expect(RunSummary.boundedNotes(Array(all.prefix(8))) == Array(all.prefix(8)))
    }

    /// The `ending` key: absent in an old payload, kept when present.
    @Test func endingIsOptionalOnTheWire() throws {
        var json: [String: Any] = [
            "id": "run_1", "projectId": "p", "agentId": "a", "state": "running",
            "cwd": "/x", "profile": "default",
        ]
        let old = try JSONDecoder().decode(
            RunSummary.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.ending == nil)
        json["ending"] = true
        let new = try JSONDecoder().decode(
            RunSummary.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(new.ending == true)
        let again = try JSONDecoder().decode(RunSummary.self, from: JSONEncoder().encode(new))
        #expect(again == new)
        let plain = try JSONEncoder().encode(old)
        #expect(!String(decoding: plain, as: UTF8.self).contains("ending"))
    }

    @Test func aSummaryFromTheWireIsBoundedAndAnOldOneHasNoNotes() throws {
        let many = Array(repeating: String(repeating: "x", count: 10_000), count: 100)
        var json: [String: Any] = [
            "id": "run_1", "projectId": "p", "agentId": "a", "state": "completed",
            "cwd": "/x", "profile": "default", "notes": many,
        ]
        let decoded = try JSONDecoder().decode(
            RunSummary.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.notes.count == 8)
        #expect(decoded.notes.allSatisfy { $0.utf8.count == 512 })
        json["notes"] = nil
        let old = try JSONDecoder().decode(
            RunSummary.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.notes.isEmpty)
    }

    // MARK: Sessions

    @Test func stateWorkRunsOnItsOwnQueue() async throws {
        #expect(!StateIO.onQueue)
        let on = try await StateIO.run { StateIO.onQueue }
        #expect(on)
    }

    // MARK: Notes

    @Test func aWatchdogWhoseSleepEndsAfterItsCancelDoesNotCloseTheNextTransfer() async throws {
        let gate = SleepGate(gated: .milliseconds(777))
        let w = World(
            persist: Self.persist, stateTransfer: .milliseconds(777),
            sleep: { try await gate.sleep($0) })
        _ = try await RunStateTests.runAndSave(w, "kept")
        // The first run's save left one sleeper; let it go.
        await gate.waitFor(1)
        gate.release(0)
        w.vms.script.withLock {
            $0.collectFrames = RunStateTests.frames("next")
            $0.collectAnswer = nil
        }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        // Sleeper 1 is the restore's watchdog, cancelled when the restore ended; sleeper 2 is
        // the save's.
        await gate.waitFor(3)
        await RunStateTests.waitFor(w, "send.collectState")
        let closes = w.log.all.filter { $0 == "bulk.close" }.count
        gate.release(1)
        try await Task.sleep(for: .milliseconds(150))
        #expect(w.log.all.filter { $0 == "bulk.close" }.count == closes)
        gate.release(2)
        _ = await w.coordinator.end(of: started.runId)
    }
}

/// A sleep that, for one duration, waits until the test lets it go and ignores a cancel: the
/// case of a sleep that returned just as its task was cancelled.
final class SleepGate: Sendable {
    let gated: Duration
    private let waiters = Mutex<[CheckedContinuation<Void, Never>?]>([])
    private let released = Mutex<Set<Int>>([])

    init(gated: Duration) { self.gated = gated }

    func sleep(_ duration: Duration) async throws {
        guard duration == gated else {
            try await Task.sleep(for: duration)
            return
        }
        await withCheckedContinuation { waiter in
            let index = waiters.withLock { list -> Int in
                list.append(waiter)
                return list.count - 1
            }
            if released.withLock({ $0.contains(index) }) { resume(index) }
        }
    }

    func release(_ index: Int) {
        released.withLock { _ = $0.insert(index) }
        resume(index)
    }

    private func resume(_ index: Int) {
        let waiter = waiters.withLock { list -> CheckedContinuation<Void, Never>? in
            guard index < list.count else { return nil }
            defer { list[index] = nil }
            return list[index]
        }
        waiter?.resume()
    }

    var count: Int { waiters.withLock { $0.count } }

    func waitFor(_ count: Int) async {
        for _ in 0..<400 where self.count < count {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
