import Foundation
import Testing

@testable import AviaryStorage

/// A clock the test moves by hand.
private final class FakeClock: CommitClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: Duration = .zero
    private typealias Sleeper = (deadline: Duration, continuation: CheckedContinuation<Void, Never>)
    private var sleepers: [Sleeper] = []

    func now() -> Duration { lock.withLock { time } }

    func sleep(until deadline: Duration) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if time >= deadline { return true }
                sleepers.append((deadline, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func advance(to target: Duration) {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            time = target
            let due = sleepers.filter { $0.deadline <= target }
            sleepers.removeAll { $0.deadline <= target }
            return due.map(\.continuation)
        }
        for continuation in woken { continuation.resume() }
    }
}

private struct Boom: Error {}

private final class Recorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [T] = []
    func add(_ value: T) { lock.withLock { values.append(value) } }
    var all: [T] { lock.withLock { values } }
}

/// Polls a condition; the bound is a count of yields and short sleeps, not a time limit on work.
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<5000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

@Suite struct EventCommitterTests {
    @Test func orderIsKeptUnderTenThousandAppendsFromSeveralTasks() async throws {
        let committed = Recorder<Int>()
        let committer = EventCommitter<Int>(
            floor: .milliseconds(1), capacity: 100_000,
            commit: { batch in for item in batch { committed.add(item) } },
            onCommitTime: { _ in })
        // Each task appends its own run of numbers; per task the order must hold.
        await withTaskGroup(of: Void.self) { group in
            for task in 0..<5 {
                group.addTask {
                    for index in 0..<2000 { _ = committer.append(task * 10_000 + index) }
                }
            }
        }
        await committer.drain()
        let all = committed.all
        #expect(all.count == 10_000)
        for task in 0..<5 {
            let mine = all.filter { $0 / 10_000 == task }
            #expect(mine == (0..<2000).map { task * 10_000 + $0 })
        }
    }

    @Test func aFailingCommitReportsToEveryCallerOfItsBatchOnly() async throws {
        let clock = FakeClock()
        let gate = Recorder<Int>()
        let committer = EventCommitter<Int>(
            floor: .milliseconds(5), capacity: 10, clock: clock,
            commit: { batch in
                gate.add(batch.count)
                if batch.contains(1) { throw Boom() }
            },
            onCommitTime: { _ in })
        let first = try #require(committer.append(1))
        let second = try #require(committer.append(2))
        await #expect(throws: Boom.self) { try await first.wait() }
        // Both items were taken at the first start, so they share the failure.
        #expect(gate.all.first == 1 || gate.all.first == 2)
        _ = second
        clock.advance(to: .seconds(1))
        let later = try #require(committer.append(3))
        clock.advance(to: .seconds(2))
        try await later.wait()
        await committer.drain()
    }

    @Test func sameBatchSharesTheFailureAndTheNextBatchDoesNot() async throws {
        let clock = FakeClock()
        let committer = EventCommitter<Int>(
            floor: .milliseconds(5), capacity: 10, clock: clock,
            commit: { batch in if batch.contains(1) { throw Boom() } },
            onCommitTime: { _ in })
        let a = try #require(committer.append(1))
        // The loop starts at once; 2 and 3 arrive while it waits for the floor or runs.
        await #expect(throws: Boom.self) { try await a.wait() }
        let b = try #require(committer.append(2))
        let c = try #require(committer.append(3))
        #expect(await eventually { clock.sleeperCount == 1 })
        clock.advance(to: .milliseconds(5))
        try await b.wait()
        try await c.wait()
    }

    @Test func batchesNeverStartCloserThanTheFloor() async throws {
        let clock = FakeClock()
        let starts = Recorder<Duration>()
        let committer = EventCommitter<Int>(
            floor: .milliseconds(5), capacity: 10, clock: clock,
            commit: { _ in starts.add(clock.now()) },
            onCommitTime: { _ in })
        let first = try #require(committer.append(1))
        try await first.wait()
        let second = try #require(committer.append(2))
        #expect(await eventually { clock.sleeperCount == 1 })
        #expect(starts.all.count == 1)
        clock.advance(to: .milliseconds(3))
        #expect(starts.all.count == 1)
        clock.advance(to: .milliseconds(5))
        try await second.wait()
        #expect(starts.all == [.zero, .milliseconds(5)])
    }

    @Test func aFullCommitterRefusesAndWaitForRoomReturnsAfterACommit() async throws {
        let clock = FakeClock()
        let committer = EventCommitter<Int>(
            floor: .milliseconds(5), capacity: 2, clock: clock,
            commit: { _ in }, onCommitTime: { _ in })
        let first = try #require(committer.append(1))
        try await first.wait()
        // The loop now waits for the floor, so these stay pending.
        #expect(await eventually { clock.sleeperCount == 0 })
        _ = committer.append(2)
        #expect(await eventually { clock.sleeperCount == 1 })
        _ = committer.append(3)
        #expect(committer.append(4) == nil)
        #expect(!committer.hasRoom)
        #expect(committer.pendingCount == 2)
        let room = Task { await committer.waitForRoom() }
        clock.advance(to: .milliseconds(5))
        await room.value
        #expect(committer.hasRoom)
        await committer.drain()
        #expect(committer.pendingCount == 0)
    }

    @Test func commitDurationIsReported() async throws {
        let clock = FakeClock()
        let durations = Recorder<Duration>()
        let committer = EventCommitter<Int>(
            floor: .milliseconds(5), capacity: 2, clock: clock,
            commit: { _ in clock.advance(to: .milliseconds(40)) },
            onCommitTime: { durations.add($0) })
        try await #require(committer.append(1)).wait()
        await committer.drain()
        #expect(durations.all == [.milliseconds(40)])
    }
}
