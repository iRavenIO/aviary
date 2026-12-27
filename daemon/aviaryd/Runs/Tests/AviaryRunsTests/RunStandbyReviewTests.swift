import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway
@testable import AviaryRuns

// Standby faults. Every test runs in a fresh temporary
// home; nothing reads or changes the real `~/.aviary` or the Application Support folder.

/// The bound only ends a test that hangs; a loaded machine must not fail the wait.
private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<6000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

private func proxyEvent(
    kind: String = "user", origin: String, attrs: [String: GatewayAttr] = [:]
) -> GatewayRecord {
    GatewayRecord(
        helper: .proxy,
        message: .event(
            GatewayEvent(
                ts: 1_700_000_000_000_000, kind: kind, origin: origin, status: "ok",
                toolUseId: "", summary: "hello", attrs: attrs, text: "", textCut: false)))
}

private let endTurn: [String: GatewayAttr] = ["stopReason": .string("end_turn"), "turn": .int(1)]

/// A record sink on a database in a temporary home.
private final class SinkFixture: Sendable {
    let home: URL
    let database: AviaryDatabase
    let sink: RecordSink

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-standby-sink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        sink = RecordSink(
            database: database,
            limits: RecordSink.Limits(
                commitFloor: .milliseconds(5), commitCeiling: .milliseconds(250),
                maxQueuedRecordsPerVM: 64, maxQueuedAlertsPerVM: 4, maxDropKindsPerVM: 4,
                overflowLogInterval: .seconds(3600)),
            log: { _ in })
    }

    func remove() async {
        await sink.flush()
        try? await database.close()
        try? FileManager.default.removeItem(at: home)
    }
}

@Suite(.timeLimit(.minutes(5))) struct RunStandbyReviewTests {
    private func world(_ standby: StandbyClocks? = nil) -> (World, StandbyTestClock) {
        let time = StandbyTestClock()
        return (World(standbyClock: time, standby: standby), time)
    }

    private func idleRun(_ w: World, _ time: StandbyTestClock) async throws -> RunID {
        let started = try await w.startRunning()
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { await w.coordinator.isStandby(started.runId) })
        return started.runId
    }

    /// Lets the clock run for `minutes` minutes, one limit at a time. Each step ends when the
    /// clock sleeps again: it has decided, and a standby it fired has finished. No fixed wait
    /// stands in for "the coordinator has reacted".
    private func pass(_ time: StandbyTestClock, minutes: Int) async {
        for _ in 0..<minutes {
            _ = await until { time.sleeperCount == 1 }
            time.advance(by: .seconds(60))
            _ = await until { time.sleeperCount == 1 }
        }
    }

    private func finish(_ w: World, _ id: RunID) async {
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    // MARK: Standby never cuts a model request

    /// Negative test, through the real record path: the proxy's request event begins the turn,
    /// and neither the idle clock nor a Pause by hand freezes the VM until the answer ends it.
    @Test func aModelRequestFromTheRecordSinkBlocksStandbyUntilTheTurnEnds() async throws {
        let standby = StandbyClocks()
        let (w, time) = world(standby)
        let f = try SinkFixture()
        standby.listen(to: f.sink)
        let started = try await w.startRunning()
        let id = started.runId
        let vm = try #require(w.vms.firstVM)
        f.sink.bind(vm: vm, run: id)
        f.sink.receive(vm: vm, record: proxyEvent(origin: "request"))
        // A long, quiet request: several idle limits pass.
        await pass(time, minutes: 4)
        #expect(!w.log.has("vms.pauseStandby"))
        #expect(!(await w.coordinator.isStandby(id)))
        do {
            try await w.coordinator.pause(id)
            Issue.record("a run in its turn was paused")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message == "The agent is working. Pause when its turn ends.")
        }
        #expect(!w.log.has("vms.pauseStandby"))
        // A tool stop does not end the turn; `end_turn` does.
        f.sink.receive(
            vm: vm,
            record: proxyEvent(
                kind: "context", origin: "response", attrs: ["stopReason": .string("tool_use")]))
        await pass(time, minutes: 2)
        #expect(!w.log.has("vms.pauseStandby"))
        f.sink.receive(
            vm: vm, record: proxyEvent(kind: "context", origin: "response", attrs: endTurn))
        await pass(time, minutes: 1)
        #expect(await until { await w.coordinator.isStandby(id) })
        await finish(w, id)
        await f.remove()
    }

    /// A side call (a title, a quota check) is not the agent's turn.
    @Test func aSideRequestDoesNotBlockStandby() async throws {
        let standby = StandbyClocks()
        let (w, time) = world(standby)
        let f = try SinkFixture()
        standby.listen(to: f.sink)
        let started = try await w.startRunning()
        let vm = try #require(w.vms.firstVM)
        f.sink.receive(vm: vm, record: proxyEvent(origin: "request", attrs: ["side": .int(1)]))
        await pass(time, minutes: 1)
        #expect(await until { await w.coordinator.isStandby(started.runId) })
        await finish(w, started.runId)
        await f.remove()
    }

    /// A submitted line begins the turn; a key typed alone does not.
    @Test func aSubmittedLineBeginsTheTurnAndAKeyDoesNot() async throws {
        let (w, time) = world()
        let started = try await w.startRunning()
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        try await gate.beforeFrame(.data(Array("ab".utf8)))
        try await gate.beforeFrame(.resize(rows: 30, columns: 100))
        let clock = try #require(standbyClock(w, started.runId))
        #expect(!clock.isTurnOpen)
        try await gate.beforeFrame(.data([0x0D]))
        #expect(clock.isTurnOpen)
        await pass(time, minutes: 3)
        #expect(!w.log.has("vms.pauseStandby"))
        clock.turnEnded()
        await pass(time, minutes: 1)
        #expect(await until { await w.coordinator.isStandby(started.runId) })
        await finish(w, started.runId)
    }

    /// A line that never reaches the model (a shell command) holds the run awake for 5 minutes
    /// only; then the idle limit counts again.
    @Test func aLineWithNoRequestLetsStandbyFireAfterFiveMinutesAndTheLimit() async throws {
        let (w, time) = world()
        let started = try await w.startRunning()
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        try await gate.beforeFrame(.data([0x0D]))
        await pass(time, minutes: 5)
        #expect(!w.log.has("vms.pauseStandby"))
        await pass(time, minutes: 2)
        #expect(await until { await w.coordinator.isStandby(started.runId) })
        await finish(w, started.runId)
    }

    /// A request record within 5 minutes of the line makes the turn firm until `end_turn`.
    @Test func aRequestAfterTheLineKeepsTheTurnUntilItEnds() async throws {
        let standby = StandbyClocks()
        let (w, time) = world(standby)
        let f = try SinkFixture()
        standby.listen(to: f.sink)
        let started = try await w.startRunning()
        let vm = try #require(w.vms.firstVM)
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        try await gate.beforeFrame(.data([0x0D]))
        await pass(time, minutes: 2)
        f.sink.receive(vm: vm, record: proxyEvent(origin: "request"))
        // Past the line's own 5 minutes, with the agent's records coming in.
        for _ in 0..<3 {
            await pass(time, minutes: 3)
            f.sink.receive(
                vm: vm,
                record: proxyEvent(
                    kind: "context", origin: "response", attrs: ["stopReason": .string("tool_use")])
            )
        }
        #expect(!w.log.has("vms.pauseStandby"))
        f.sink.receive(
            vm: vm, record: proxyEvent(kind: "context", origin: "response", attrs: endTurn))
        await pass(time, minutes: 1)
        #expect(await until { await w.coordinator.isStandby(started.runId) })
        await finish(w, started.runId)
        await f.remove()
    }

    /// A turn whose end never comes (an interrupt, a failed request) never leads to
    /// standby by itself: a long quiet request or tool looks the same, and nothing would wake
    /// it. Pause by hand is refused for 5 minutes after the last model request, then works.
    @Test func aTurnWithNoEndNeverStandsByButCanBePausedByHand() async throws {
        let standby = StandbyClocks()
        let (w, time) = world(standby)
        let f = try SinkFixture()
        standby.listen(to: f.sink)
        let started = try await w.startRunning()
        let id = started.runId
        let vm = try #require(w.vms.firstVM)
        f.sink.receive(vm: vm, record: proxyEvent(origin: "request"))
        await pass(time, minutes: 4)
        #expect(!w.log.has("vms.pauseStandby"))
        do {
            try await w.coordinator.pause(id)
            Issue.record("a run in its turn was paused")
        } catch {
            #expect(error.message == "The agent is working. Pause when its turn ends.")
        }
        // Twenty silent minutes later the run is still awake.
        for _ in 0..<20 {
            await pass(time, minutes: 1)
            _ = await until { time.sleeperCount == 1 }
        }
        #expect(!w.log.has("vms.pauseStandby"))
        #expect(!(await w.coordinator.isStandby(id)))
        try await w.coordinator.pause(id)
        #expect(await w.coordinator.isStandby(id))
        await finish(w, id)
        await f.remove()
    }

    /// Other traffic and output do not hold Pause back; only a model request does.
    @Test func pauseByHandCountsFromTheLastModelRequest() async throws {
        let (w, time) = world()
        let started = try await w.startRunning()
        let clock = try #require(standbyClock(w, started.runId))
        _ = await until { time.sleeperCount == 1 }
        clock.turnBegan()
        time.advance(by: .seconds(200))
        // A second request moves the limit on.
        clock.turnBegan()
        time.advance(by: .seconds(299))
        // Output and other records do not.
        clock.activity()
        #expect(clock.isTurnBusy)
        #expect(clock.isTurnOpen)
        time.advance(by: .seconds(1))
        #expect(!clock.isTurnBusy)
        // For the clock the turn is still open: it does not fire.
        #expect(clock.isTurnOpen)
        try await w.coordinator.pause(started.runId)
        #expect(await w.coordinator.isStandby(started.runId))
        // The Pause ended the turn.
        #expect(!clock.isTurnOpen)
        await finish(w, started.runId)
    }

    /// Negative test: Pause by hand during a tentative turn is refused like a firm one.
    @Test func pauseByHandDuringATentativeTurnIsRefused() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        try await gate.beforeFrame(.data(Array("ls\r".utf8)))
        do {
            try await w.coordinator.pause(started.runId)
            Issue.record("a run in a tentative turn was paused")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message == "The agent is working. Pause when its turn ends.")
        }
        #expect(!w.log.has("vms.pauseStandby"))
        await finish(w, started.runId)
    }

    /// A request event that comes after the VM froze (sent just before) wakes the run.
    @Test func aTurnThatBeginsOnStandbyWakesTheRun() async throws {
        let standby = StandbyClocks()
        let (w, time) = world(standby)
        let id = try await idleRun(w, time)
        let vm = try #require(w.vms.firstVM)
        standby.turnSignal(vm: vm, .began)
        #expect(await until { w.log.has("vms.resumeStandby") })
        #expect(await until { w.records.run(id)?.state == .running })
        #expect(w.records.hostEvents.withLock { $0 } == ["standby", "wake"])
        await finish(w, id)
    }

    private func standbyClock(_ w: World, _ id: RunID) -> StandbyClock? {
        guard let gate = w.relays.context.withLock({ $0 })?.standby as? StandbyTerminalGate
        else { return nil }
        return gate.clock
    }

    // MARK: A stale snapshot cannot undo a standby change

    @Test func aSnapshotOlderThanTheStandbyPauseIsDropped() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        let vm = try #require(w.vms.firstVM)
        // Read before the standby pause: the VM ran.
        await w.coordinator.vmPauseChanged(VMPauseSnapshot(generation: 1, reasons: [:]))
        #expect(w.records.run(id)?.state == .paused)
        #expect(await w.coordinator.isStandby(id))
        // After the wake, a snapshot read while the VM was on standby comes late.
        _ = try await w.coordinator.attach(id)
        #expect(w.records.run(id)?.state == .running)
        await w.coordinator.vmPauseChanged(
            VMPauseSnapshot(generation: 2, reasons: [vm: [.standby]]))
        #expect(w.records.run(id)?.state == .running)
        // A newer snapshot is applied: a sleep pause after the wake.
        await w.coordinator.vmPauseChanged(
            VMPauseSnapshot(generation: 10, reasons: [vm: [.sleep]]))
        #expect(w.records.run(id)?.state == .paused)
        #expect(!(await w.coordinator.isStandby(id)))
        await finish(w, id)
    }

    // MARK: Memory waits name the runs with no terminal

    @Test func aStartThatWaitsForMemoryNamesTheRunsWithNoTerminal() async throws {
        let (w, _) = world()
        let first = try await w.startRunning()
        (w.relays.made.withLock { $0 } as? FakeRelay)?.terminals.withLock { $0 = 0 }
        w.vms.waitForMemory.withLock { $0 = true }
        let second = Task { try await w.startRunning() }
        #expect(await until { w.progressLines.contains { $0.contains("Waiting for memory") } })
        let line = try #require(w.progressLines.first { $0.contains("Waiting for memory") })
        #expect(line.contains("aviary stop \(first.runId.rawValue)"))
        w.vms.waitForMemory.withLock { $0 = false }
        let started = try await second.value
        // `agentExits` reaches only the first VM, so two runs end by Stop.
        try await w.coordinator.stop(started.runId)
        try await w.coordinator.stop(first.runId)
    }

    /// Negative test: a `capacity` refusal that stopping runs cannot fix names no run.
    @Test func aCapacityRefusalOtherThanDiskNamesNoRun() async throws {
        let (w, _) = world()
        let first = try await w.startRunning()
        (w.relays.made.withLock { $0 } as? FakeRelay)?.terminals.withLock { $0 = 0 }
        w.vms.failStart.withLock {
            $0 = AviaryError(.capacity, message: "The workspace is too large to clone.")
        }
        do {
            _ = try await w.startRunning()
            Issue.record("the start did not fail")
        } catch let error as AviaryError {
            #expect(error.code == .capacity)
            #expect(!error.message.contains("aviary stop"))
        }
        w.vms.failStart.withLock { $0 = nil }
        await finish(w, first.runId)
    }

    // MARK: A resume that lands late

    @Test func aLateResumeWakesTheRunAndPauseWorksAgain() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        let vm = try #require(w.vms.firstVM)
        w.vms.lateResume.withLock { $0 = true }
        await #expect(throws: AviaryError.self) { _ = try await w.coordinator.attach(id) }
        #expect(await w.coordinator.isStandby(id))
        w.vms.lateResume.withLock { $0 = false }
        w.vms.landLateResume(vm)
        let snapshot = try #require(await w.vms.pauseSnapshot())
        await w.coordinator.vmPauseChanged(snapshot)
        #expect(w.records.run(id)?.state == .running)
        #expect(!(await w.coordinator.isStandby(id)))
        #expect(w.records.hostEvents.withLock { $0 } == ["standby", "wake"])
        // The clock counts again, and a Pause by hand pauses.
        try await w.coordinator.pause(id)
        #expect(w.log.count("vms.pauseStandby") == 2)
        #expect(await w.coordinator.isStandby(id))
        await finish(w, id)
    }

    /// The clock's standby pause is over for every caller that awaited it, not only
    /// for the clock. A late resume that lands at once after a wake that waited for the pause
    /// is a wake, whichever task the actor runs first. The clock's own call is still on its way
    /// here: its loop has not slept again.
    @Test func aLateResumeRightAfterTheClocksPauseWakesTheRun() async throws {
        let (w, time) = world()
        // The clock's task gets a low priority and the wake the highest, so the actor tends to
        // run the clock's call last: the order of the failure seen under load. Not `.background`:
        // macOS gives such a task next to no time on a busy Mac.
        let started = try await Task(priority: .utility) { try await w.startRunning() }.value
        let id = started.runId
        let vm = try #require(w.vms.firstVM)
        w.vms.holdPause.withLock { $0 = true }
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { w.log.has("vms.pauseStandby") })
        w.vms.lateResume.withLock { $0 = true }
        let attach = Task(priority: .high) { () -> Bool in
            do {
                _ = try await w.coordinator.attach(id)
                return false
            } catch {
                return true
            }
        }
        w.vms.holdPause.withLock { $0 = false }
        #expect(await attach.value)
        w.vms.lateResume.withLock { $0 = false }
        w.vms.landLateResume(vm)
        let snapshot = try #require(await w.vms.pauseSnapshot())
        await w.coordinator.vmPauseChanged(snapshot)
        #expect(w.records.run(id)?.state == .running)
        #expect(!(await w.coordinator.isStandby(id)))
        #expect(w.records.hostEvents.withLock { $0 } == ["standby", "wake"])
        await finish(w, id)
    }

    // MARK: A failed wake at the run's end

    @Test func aWakeThatFailsTwiceSkipsTheSaveWithANote() async throws {
        let time = StandbyTestClock()
        let w = World(persist: ["~/.claude"], standbyClock: time)
        let id = try await idleRun(w, time)
        w.vms.failResume.withLock { $0 = AviaryError(.internal, message: "resume failed") }
        await finish(w, id)
        #expect(w.log.count("vms.resumeStandby.failed") == 2)
        #expect(!w.log.has("bulk.open"))
        #expect(w.records.hostEvents.withLock { $0 } == ["standby", "wake"])
        let notes = await w.coordinator.notes(for: id)
        #expect(notes.contains { $0.contains("could not be woken from standby") })
    }

    @Test func aWakeThatWorksTheSecondTimeSavesTheState() async throws {
        let time = StandbyTestClock()
        let w = World(persist: ["~/.claude"], standbyClock: time)
        let id = try await idleRun(w, time)
        w.vms.failResumeOnce.withLock { $0 = true }
        await finish(w, id)
        #expect(w.log.count("vms.resumeStandby.failed") == 1)
        #expect(w.log.has("vms.resumeStandby"))
        let notes = await w.coordinator.notes(for: id)
        #expect(!notes.contains { $0.contains("could not be woken") })
    }

    // MARK: No wake without a standby

    @Test func aWakeBeforeThePauseRecordsNothingAndCallsNoResume() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        let clock = try #require(standbyClock(w, started.runId))
        // The clock decided, but its call has not reached the coordinator.
        #expect(clock.markStanding())
        try await w.coordinator.wakeFromStandby(started.runId, cause: .input)
        #expect(!w.log.has("vms.resumeStandby"))
        #expect(w.records.hostEvents.withLock { $0 }.isEmpty)
        #expect(!clock.isStanding)
        await finish(w, started.runId)
    }

    // MARK: Pause by hand while the clock's pause is under way

    @Test func pauseByHandWaitsForAStandbyUnderWay() async throws {
        let (w, time) = world()
        let started = try await w.startRunning()
        w.vms.holdPause.withLock { $0 = true }
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { w.log.has("vms.pauseStandby") })
        let pause = Task { try await w.coordinator.pause(started.runId) }
        try await Task.sleep(for: .milliseconds(50))
        w.vms.holdPause.withLock { $0 = false }
        try await pause.value
        // The reply comes after the pause: the run is Paused when it returns.
        #expect(w.records.run(started.runId)?.state == .paused)
        #expect(w.log.count("vms.pauseStandby") == 1)
        await finish(w, started.runId)
    }
}
