import Foundation
import Synchronization
import Testing

@testable import AviaryStorage

/// A clock the test moves by hand. A sleeper wakes when its deadline passes or its task is
/// cancelled, as the real clock's sleep does.
final class StallClock: CommitClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: Duration = .zero
    private var nextId = 0
    private var sleepers:
        [Int: (deadline: Duration, continuation: CheckedContinuation<Void, Never>)] =
            [:]

    func now() -> Duration { lock.withLock { time } }

    func sleep(until deadline: Duration) async {
        let id = lock.withLock {
            nextId += 1
            return nextId
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = lock.withLock {
                    if time >= deadline || Task.isCancelled { return true }
                    sleepers[id] = (deadline, continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let parked = lock.withLock { sleepers.removeValue(forKey: id) }
            parked?.continuation.resume()
        }
    }

    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func advance(to target: Duration) {
        let woken = lock.withLock {
            time = target
            let due = sleepers.filter { $0.value.deadline <= target }
            for key in due.keys { sleepers.removeValue(forKey: key) }
            return due.values.map(\.continuation)
        }
        for continuation in woken { continuation.resume() }
    }
}

func stallEventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<5000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

/// A commit in flight is watched with the committer's clock; no test waits on real time.
@Suite struct CommitStallTests {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var open = false
        func wait() async {
            await withCheckedContinuation { c in
                let go = lock.withLock {
                    if open { return true }
                    continuation = c
                    return false
                }
                if go { c.resume() }
            }
        }
        func release() {
            let c = lock.withLock {
                open = true
                defer { continuation = nil }
                return continuation
            }
            c?.resume()
        }
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var stalls: [CommitStall] = []
        private(set) var times: [Duration] = []
        func stall(_ s: CommitStall) { lock.withLock { stalls.append(s) } }
        func time(_ d: Duration) { lock.withLock { times.append(d) } }
        var stallList: [CommitStall] { lock.withLock { stalls } }
        var timeList: [Duration] { lock.withLock { times } }
    }

    private func make(
        _ clock: StallClock, _ seen: Seen, _ gate: Gate?
    ) -> EventCommitter<Int> {
        EventCommitter<Int>(
            floor: .zero, ceiling: .milliseconds(250), capacity: 10, clock: clock,
            commit: { _ in await gate?.wait() },
            onCommitTime: { seen.time($0) }, stallLimit: .seconds(10),
            onCommitStalled: { seen.stall($0) })
    }

    @Test func slowIsReportedWhileTheCommitStillRuns() async throws {
        let clock = StallClock()
        let seen = Seen()
        let gate = Gate()
        let committer = make(clock, seen, gate)
        let ticket = try #require(committer.append(1))
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .milliseconds(300))
        #expect(await stallEventually { seen.stallList == [.slow] })
        #expect(seen.timeList.isEmpty)
        gate.release()
        try await ticket.wait()
    }

    @Test func stalledIsReportedAfterTheLimitOnceEach() async throws {
        let clock = StallClock()
        let seen = Seen()
        let gate = Gate()
        let committer = make(clock, seen, gate)
        let ticket = try #require(committer.append(1))
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .milliseconds(300))
        #expect(await stallEventually { seen.stallList == [.slow] })
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(11))
        #expect(await stallEventually { seen.stallList == [.slow, .stalled] })
        clock.advance(to: .seconds(60))
        gate.release()
        try await ticket.wait()
        #expect(seen.stallList == [.slow, .stalled, .returned])
        // The late return is still timed.
        #expect(seen.timeList == [.seconds(60)])
    }

    @Test func aFastCommitReportsNothingExtraAndLeavesNoWatcher() async throws {
        let clock = StallClock()
        let seen = Seen()
        let committer = make(clock, seen, nil)
        let ticket = try #require(committer.append(1))
        try await ticket.wait()
        #expect(await stallEventually { clock.sleeperCount == 0 })
        clock.advance(to: .seconds(60))
        await committer.drain()
        #expect(seen.stallList.isEmpty)
        #expect(seen.timeList.count == 1)
    }
}

/// The health follows the stall reports and a late return never heals.
@Suite(.timeLimit(.minutes(1))) struct LogHealthStallTests {
    @Test func slowThenStalledFailsWithTheExactReason() async throws {
        let f = try LogHealthTests.Fixture()
        defer { f.remove() }
        await f.health.commitStalled(.slow)
        #expect(f.health.state == .slow)
        #expect(f.pauses.withLock { $0.isEmpty })
        await f.health.commitStalled(.stalled)
        #expect(f.health.state == .failed("a write did not return"))
        #expect(f.pauses.withLock { $0.count } == 1)
        #expect(f.records.withLock { $0.first?.0 } == "a write did not return")
    }

    @Test func aLateReturnDoesNotHeal() async throws {
        let f = try LogHealthTests.Fixture()
        defer { f.remove() }
        await f.health.commitStalled(.stalled)
        f.health.commitTime(.milliseconds(1))
        f.health.commitTime(.seconds(20))
        #expect(f.health.state.isFailed)
        await f.health.commitStalled(.slow)
        #expect(f.health.state.isFailed)
    }
}

/// The timer checks the disk with no commits and stops with the last run.
@Suite struct LogHealthTimerTests {
    private final class Counts: @unchecked Sendable {
        private let lock = NSLock()
        private var live = 1
        private var disk = 0
        private var probes = 0
        private var stalls: [CommitStall] = []
        var liveCount: Int {
            get { lock.withLock { live } }
            set { lock.withLock { live = newValue } }
        }
        func checked() { lock.withLock { disk += 1 } }
        func probed() { lock.withLock { probes += 1 } }
        func stalled(_ s: CommitStall) { lock.withLock { stalls.append(s) } }
        var diskChecks: Int { lock.withLock { disk } }
        var probeCount: Int { lock.withLock { probes } }
        var stallList: [CommitStall] { lock.withLock { stalls } }
    }

    private func make(_ clock: StallClock, _ counts: Counts, hang: Gate2? = nil) -> LogHealthTimer {
        LogHealthTimer(
            clock: clock, interval: .seconds(5), stallLimit: .seconds(10),
            liveRuns: { counts.liveCount }, checkDisk: { counts.checked() },
            probe: {
                counts.probed()
                await hang?.wait()
            },
            onStall: { counts.stalled($0) })
    }

    final class Gate2: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var open = false
        func wait() async {
            await withCheckedContinuation { c in
                let go = lock.withLock {
                    if open { return true }
                    waiters.append(c)
                    return false
                }
                if go { c.resume() }
            }
        }
        func release() {
            let all = lock.withLock {
                open = true
                defer { waiters = [] }
                return waiters
            }
            for c in all { c.resume() }
        }
    }

    @Test func checksTheDiskOnATimerWithNoCommitsAndStopsWithTheLastRun() async throws {
        let clock = StallClock()
        let counts = Counts()
        let timer = make(clock, counts)
        await timer.evaluate()
        #expect(timer.isRunning)
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(5))
        #expect(await stallEventually { counts.diskChecks == 1 })
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(10))
        #expect(await stallEventually { counts.diskChecks == 2 })
        // The last run ends: the next look stops the loop, and nothing is checked again.
        counts.liveCount = 0
        await timer.evaluate()
        #expect(!timer.isRunning)
        clock.advance(to: .seconds(60))
        #expect(counts.diskChecks == 2)
        #expect(clock.sleeperCount == 0)
    }

    @Test func theLoopEndsByItselfWhenNoRunLivesAtATick() async throws {
        let clock = StallClock()
        let counts = Counts()
        let timer = make(clock, counts)
        await timer.evaluate()
        #expect(await stallEventually { clock.sleeperCount == 1 })
        counts.liveCount = 0
        clock.advance(to: .seconds(5))
        #expect(await stallEventually { !timer.isRunning })
        #expect(counts.diskChecks == 0)
    }

    @Test func aHungProbeIsSlowThenStalledOnceEach() async throws {
        let clock = StallClock()
        let counts = Counts()
        let hang = Gate2()
        let timer = make(clock, counts, hang: hang)
        await timer.evaluate()
        for step in 1...4 {
            #expect(await stallEventually { clock.sleeperCount == 1 })
            clock.advance(to: .seconds(5 * step))
            #expect(await stallEventually { counts.diskChecks == step })
        }
        #expect(counts.probeCount == 1)
        #expect(counts.stallList == [.slow, .stalled])
        hang.release()
        timer.stop()
    }

    @Test func aProbeThatReturnsInTimeReportsNothing() async throws {
        let clock = StallClock()
        let counts = Counts()
        let timer = make(clock, counts)
        await timer.evaluate()
        for step in 1...3 {
            #expect(await stallEventually { clock.sleeperCount == 1 })
            clock.advance(to: .seconds(5 * step))
            #expect(await stallEventually { counts.diskChecks == step })
            #expect(await stallEventually { counts.probeCount == step })
        }
        #expect(counts.stallList.isEmpty)
        timer.stop()
    }
}
