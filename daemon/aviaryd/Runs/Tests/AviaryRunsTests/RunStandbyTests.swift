import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A clock the test moves by hand.
final class StandbyTestClock: TelemetryClock {
    private struct Sleeper {
        var deadline: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var now: Duration = .seconds(1_000)
        var sleepers: [Int: Sleeper] = [:]
        var cancelled: Set<Int> = []
        var nextID = 0
    }
    private let state = Mutex(State())

    func now() -> Duration { state.withLock { $0.now } }
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(for duration: Duration) async throws {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let outcome = state.withLock { state -> Bool? in
                    if state.cancelled.contains(id) { return false }
                    if duration <= .zero { return true }
                    state.sleepers[id] = Sleeper(
                        deadline: state.now + duration, continuation: continuation)
                    return nil
                }
                switch outcome {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper }
                state.cancelled.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now += duration
            let now = state.now
            let ids = state.sleepers.filter { $0.value.deadline <= now }.map(\.key)
            return ids.compactMap { state.sleepers.removeValue(forKey: $0) }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

private final class Counter: Sendable {
    let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
}

/// The standby clock alone (E82).
@Suite struct StandbyClockTests {
    private func make() -> (StandbyTestClock, StandbyClock, Counter) {
        let time = StandbyTestClock()
        let fired = Counter()
        let clock = StandbyClock(clock: time) { fired.value.withLock { $0 += 1 } }
        return (time, clock, fired)
    }

    @Test func theLimitIsSixtySeconds() {
        #expect(StandbyClock.idleLimit == .seconds(60))
    }

    @Test func idleFiresOnceAfterSixtySeconds() async {
        let (time, clock, fired) = make()
        defer { clock.end() }
        clock.start()
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(59))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(fired.count == 0)
        time.advance(by: .seconds(1))
        #expect(await until { fired.count == 1 })
        #expect(clock.isStanding)
        // Standing: more idle time fires nothing more.
        for _ in 0..<3 {
            #expect(await until { time.sleeperCount == 1 })
            time.advance(by: .seconds(120))
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(fired.count == 1)
        #expect(clock.fireCount == 1)
    }

    @Test func outputAndInputResetTheIdleTime() async {
        let (time, clock, fired) = make()
        defer { clock.end() }
        clock.start()
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(50))
        clock.activity()  // output
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(10))
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(30))
        clock.activity()  // input
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(59))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(fired.count == 0)
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(1))
        #expect(await until { fired.count == 1 })
    }

    @Test(arguments: [StandbyClock.Block.exchange, .checkpoint, .changeSet, .ssh])
    func aBlockKeepsTheRunAwake(_ block: StandbyClock.Block) async {
        let (time, clock, fired) = make()
        defer { clock.end() }
        clock.start()
        clock.begin(block)
        for _ in 0..<4 {
            #expect(await until { time.sleeperCount == 1 })
            time.advance(by: .seconds(60))
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(fired.count == 0)
        clock.end(block)
        // The end of the block counts as activity: a full minute more is needed.
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { fired.count == 1 })
    }

    @Test func wokeLetsItFireAgainAfterANewMinute() async {
        let (time, clock, fired) = make()
        defer { clock.end() }
        clock.start()
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { fired.count == 1 })
        clock.woke()
        #expect(!clock.isStanding)
        for _ in 0..<3 {
            #expect(await until { time.sleeperCount == 1 })
            time.advance(by: .seconds(60))
        }
        #expect(await until { fired.count == 2 })
    }

    @Test func markStandingTwiceIsRefusedTheSecondTime() {
        let (_, clock, _) = make()
        #expect(clock.markStanding())
        #expect(!clock.markStanding())
        clock.end()
        clock.woke()
        #expect(!clock.markStanding())
    }

    // MARK: Negative test: an ended clock never fires

    @Test func anEndedClockNeverFires() async {
        let (time, clock, fired) = make()
        clock.start()
        #expect(await until { time.sleeperCount == 1 })
        clock.end()
        time.advance(by: .seconds(600))
        clock.start()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fired.count == 0)
        #expect(clock.hasEnded)
    }

    @Test func theRegistryRoutesNetworkActivityByVM() async {
        let (time, clock, fired) = make()
        defer { clock.end() }
        let clocks = StandbyClocks()
        let run = RunID(generator: ULIDGenerator())
        let vm = VMID(rawValue: "vm-1")
        clocks.register(clock, run: run, vm: vm)
        clock.start()
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(40))
        clocks.networkActivity(vm: vm)
        clocks.networkActivity(vm: VMID(rawValue: "vm-2"))
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(30))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(fired.count == 0)
        let held = clocks.begin(.changeSet, run: run)
        #expect(held === clock)
        clocks.remove(run: run)
        #expect(clocks.clock(run: run) == nil)
        #expect(clocks.begin(.changeSet, run: run) == nil)
    }
}

/// Standby and Pause through the coordinator (E82, E83).
@Suite struct RunStandbyTests {
    private func world() -> (World, StandbyTestClock) {
        let time = StandbyTestClock()
        return (World(standbyClock: time), time)
    }

    /// Starts a run and lets it go idle until it is on standby.
    private func idleRun(_ w: World, _ time: StandbyTestClock) async throws -> RunID {
        let started = try await w.startRunning()
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { await w.coordinator.isStandby(started.runId) })
        return started.runId
    }

    private func finish(_ w: World, _ id: RunID) async {
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func anIdleRunGoesOnStandbyAndIsRecordedPaused() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        #expect(w.records.run(id)?.state == .paused)
        #expect(w.records.history(id).suffix(2) == [.running, .paused])
        #expect(w.records.hostEvents.withLock { $0 } == ["standby"])
        #expect(w.log.count("vms.pauseStandby") == 1)
        await finish(w, id)
    }

    @Test func anAttachWakesTheRunFirst() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        _ = try await w.coordinator.attach(id)
        let lines = w.log.all
        let resume = try #require(lines.firstIndex(of: "vms.resumeStandby"))
        let attach = try #require(lines.firstIndex(of: "relay.attach"))
        #expect(resume < attach)
        #expect(w.records.run(id)?.state == .running)
        #expect(w.records.hostEvents.withLock { $0 } == ["standby", "wake"])
        #expect(!(await w.coordinator.isStandby(id)))
        await finish(w, id)
    }

    @Test func aFrameToTheGuestWakesTheRunFirst() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        try await gate.beforeFrame(.data([0x61]))
        #expect(w.log.has("vms.resumeStandby"))
        #expect(w.records.run(id)?.state == .running)
        await finish(w, id)
    }

    @Test func stopWakesTheRunBeforeItStopsIt() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        let task = Task { try await w.coordinator.stop(id) }
        #expect(await until { w.log.has("vms.resumeStandby") })
        w.agentExits()
        try await task.value
        _ = await w.coordinator.end(of: id)
        let lines = w.log.all
        let resume = try #require(lines.firstIndex(of: "vms.resumeStandby"))
        let stop = try #require(lines.firstIndex(of: "vms.stop"))
        #expect(resume < stop)
        #expect(w.records.hostEvents.withLock { $0 } == ["standby", "wake"])
    }

    @Test func pauseByHandIsStandbyAtOnce() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        try await w.coordinator.pause(started.runId)
        #expect(await w.coordinator.isStandby(started.runId))
        #expect(w.records.run(started.runId)?.state == .paused)
        #expect(w.records.hostEvents.withLock { $0 } == ["standby"])
        await finish(w, started.runId)
    }

    @Test func aMacWakeDoesNotEndAStandby() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        let vm = try #require(w.vms.firstVM)
        // After a sleep the VM manager still reports the VM paused, for standby.
        await w.coordinator.vmPauseChanged(paused: [vm])
        #expect(await w.coordinator.isStandby(id))
        #expect(w.records.run(id)?.state == .paused)
        #expect(!w.log.has("vms.resumeStandby"))
        await finish(w, id)
    }

    @Test func theCapacityRefusalNamesRunsWithNoTerminal() async throws {
        let (w, _) = world()
        let first = try await w.startRunning()
        (w.relays.made.withLock { $0 } as? FakeRelay)?.terminals.withLock { $0 = 0 }
        w.free.withLock { $0 = 0 }
        do {
            _ = try await w.startRunning()
            Issue.record("the second run started with no free space")
        } catch let error as AviaryError {
            #expect(error.code == .capacity)
            #expect(error.message.contains("aviary stop \(first.runId.rawValue)"))
        }
        w.free.withLock { $0 = 50 << 30 }
        await finish(w, first.runId)
    }

    @Test func theHintNamesAtMostFiveRuns() {
        let generator = ULIDGenerator()
        let ids = (1...7).map { _ in RunID(generator: generator) }
        let text = RunCoordinator.unattachedHint(ids)
        #expect(text.contains("aviary stop \(ids[4].rawValue)"))
        #expect(!text.contains("aviary stop \(ids[5].rawValue)"))
        #expect(text.contains("2 more"))
        #expect(RunCoordinator.unattachedHint([]).isEmpty)
    }

    // MARK: Negative tests

    @Test func pauseOfARunThatIsNotRunningIsRefused() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        await finish(w, started.runId)
        do {
            try await w.coordinator.pause(started.runId)
            Issue.record("an ended run was paused")
        } catch {
            #expect(error.code == .invalidState)
        }
        do {
            try await w.coordinator.pause(RunID(generator: ULIDGenerator()))
            Issue.record("an unknown run was paused")
        } catch {
            #expect(error.code == .notFound)
        }
        #expect(!w.log.has("vms.pauseStandby"))
    }

    @Test func aSecondPauseChangesNothing() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        try await w.coordinator.pause(started.runId)
        let history = w.records.history(started.runId)
        try await w.coordinator.pause(started.runId)
        #expect(w.log.count("vms.pauseStandby") == 1)
        #expect(w.records.history(started.runId) == history)
        #expect(w.records.hostEvents.withLock { $0 } == ["standby"])
        await finish(w, started.runId)
    }

    @Test func standbyNeverFiresForARunBeingStopped() async throws {
        let (w, time) = world()
        let started = try await w.startRunning()
        #expect(await until { time.sleeperCount == 1 })
        w.vms.holdStop.withLock { $0 = true }
        let task = Task { try await w.coordinator.stop(started.runId) }
        #expect(await until { w.log.has("vms.stop") })
        for _ in 0..<3 {
            time.advance(by: .seconds(120))
            try await Task.sleep(for: .milliseconds(20))
        }
        do {
            try await w.coordinator.pause(started.runId)
            Issue.record("a run being stopped was paused")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(!w.log.has("vms.pauseStandby"))
        w.vms.holdStop.withLock { $0 = false }
        _ = try? await task.value
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.records.hostEvents.withLock { $0 }.isEmpty)
    }

    @Test func aFailedWakeRefusesTheAttachAndKeepsTheRunPaused() async throws {
        let (w, time) = world()
        let id = try await idleRun(w, time)
        w.vms.failResume.withLock { $0 = AviaryError(.internal, message: "resume failed") }
        do {
            _ = try await w.coordinator.attach(id)
            Issue.record("a run that could not be woken was attached")
        } catch {
            #expect(error.message.contains("could not be woken"))
        }
        #expect(!w.log.has("relay.attach"))
        // The frame gate fails too, so the frame is not delivered.
        let gate = try #require(w.relays.context.withLock { $0 }?.standby)
        await #expect(throws: AviaryError.self) { try await gate.beforeFrame(.data([0x61])) }
        #expect(w.records.run(id)?.state == .paused)
        #expect(await w.coordinator.isStandby(id))
        w.vms.failResume.withLock { $0 = nil }
        await finish(w, id)
    }

    @Test func aWakeDuringThePauseWaitsForItAndResumesAfter() async throws {
        let (w, _) = world()
        let started = try await w.startRunning()
        w.vms.holdPause.withLock { $0 = true }
        let pause = Task { try await w.coordinator.pause(started.runId) }
        #expect(await until { w.log.has("vms.pauseStandby") })
        let attach = Task { try await w.coordinator.attach(started.runId) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!w.log.has("vms.resumeStandby"))
        w.vms.holdPause.withLock { $0 = false }
        try await pause.value
        _ = try await attach.value
        #expect(w.log.has("vms.resumeStandby"))
        #expect(w.vms.standing.withLock { $0 }.isEmpty)
        #expect(w.records.run(started.runId)?.state == .running)
        await finish(w, started.runId)
    }
}
