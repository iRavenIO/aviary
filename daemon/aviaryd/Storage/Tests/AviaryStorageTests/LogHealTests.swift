import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// A clock that moves only when a test moves it.
private final class HealClock: CommitClock, @unchecked Sendable {
    private let time = HealthLocked<Duration>(.zero)
    func now() -> Duration { time.withLock { $0 } }
    func advance(_ by: Duration) { time.withLock { $0 += by } }
    func sleep(until deadline: Duration) async {
        while now() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A log that failed only for a write that did not return heals by itself.
@Suite(.timeLimit(.minutes(5))) struct LogHealTests {
    private final class Fixture: Sendable {
        let home: URL
        let clock = HealClock()
        let unpauses = HealthLocked(0)
        let healed = HealthLocked(0)
        let reports = HealthLocked<[String]>([])
        /// What the next test writes take, in order; then nothing. `writes` counts them.
        let takes = HealthLocked<[Duration]>([])
        let writes = HealthLocked(0)
        let health: LogHealth

        /// - Parameter duringWrite: runs inside the test write of this number, from 1.
        init(duringWrite: Int = 0, then: (@Sendable (LogHealth) async -> Void)? = nil) throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-log-heal-\(UUID().uuidString)", isDirectory: true)
            let folder = try DataFolder.open(home: home)
            let (unpauses, healed, takes, clock) = (unpauses, healed, takes, clock)
            let (writes, reports) = (writes, reports)
            let box = HealthLocked<LogHealth?>(nil)
            health = LogHealth(
                folder: folder, reserveBytes: 1 << 20, freeSpace: { 1 << 40 }, pause: { _ in },
                unpause: { unpauses.withLock { $0 += 1 } }, writeFailureRecord: { _ in },
                report: { line in reports.withLock { $0.append(line) } }, clock: clock,
                testCommit: {
                    let number = writes.withLock {
                        $0 += 1
                        return $0
                    }
                    clock.advance(takes.withLock { $0.isEmpty ? .zero : $0.removeFirst() })
                    if number == duringWrite, let health = box.withLock({ $0 }) {
                        await then?(health)
                    }
                },
                writeRecoveryRecord: { _ in healed.withLock { $0 += 1 } })
            box.withLock { $0 = health }
        }

        var unpaused: Int { unpauses.withLock { $0 } }
        var written: Int { writes.withLock { $0 } }
        /// Moves the clock on until no healing runs.
        func settle() async {
            let ticking = Task {
                while !Task.isCancelled {
                    clock.advance(.milliseconds(100))
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }
            await health.healingEnded()
            ticking.cancel()
        }
        func stallAndReturn() async {
            await health.commitStalled(.stalled)
            await health.commitStalled(.returned)
            await settle()
        }
        func remove() { try? FileManager.default.removeItem(at: home) }
    }

    @Test func aStalledWriteThatReturnsHealsTheLog() async throws {
        let f = try Fixture()
        await f.health.start()
        await f.health.commitStalled(.stalled)
        #expect(f.health.state.isFailed)
        #expect(f.unpaused == 0)
        await f.stallAndReturn()
        #expect(f.health.state == .healthy)
        #expect(f.unpaused == 1)
        #expect(f.healed.withLock { $0 } == 1)
        f.remove()
    }

    /// Slow, slow, good: the VMs go on only after the good write.
    @Test func slowTestWritesAreTriedAgain() async throws {
        let f = try Fixture()
        await f.health.start()
        f.takes.withLock { $0 = [.seconds(3), .seconds(3), .seconds(1)] }
        await f.stallAndReturn()
        #expect(f.health.state == .healthy)
        #expect(f.written == 3)
        #expect(f.unpaused == 1)
        f.remove()
    }

    /// Security negative test: a write error between two tries ends the healing for good.
    @Test func aWriteErrorInBetweenEndsTheHealing() async throws {
        let f = try Fixture(duringWrite: 1) { await $0.writeFailed("disk I/O error") }
        await f.health.start()
        await f.stallAndReturn()
        #expect(f.health.state.isFailed)
        #expect(f.written == 1)
        #expect(f.unpaused == 0)
        f.remove()
    }

    /// Two writes that return together, and a person who resumes meanwhile: one healing, and
    /// no error for anyone.
    @Test func twoReturnsAndAResumeAreOne() async throws {
        let answer = HealthLocked<String?>("unasked")
        let f = try Fixture(duringWrite: 1) { health in
            async let one = health.resume {}
            async let two = health.resume {}
            let both = await [one, two].compactMap { $0 }
            answer.withLock { $0 = both.first }
        }
        await f.health.start()
        await f.health.commitStalled(.stalled)
        await f.health.commitStalled(.returned)
        await f.health.commitStalled(.returned)
        await f.settle()
        #expect(answer.withLock { $0 } == nil)
        #expect(f.health.state == .healthy)
        #expect(f.unpaused == 1)
        #expect(f.reports.withLock { $0 } == [])
        f.remove()
    }

    @Test func reportsAreHandledInTheOrderTheyCame() async throws {
        let f = try Fixture()
        await f.health.start()
        for _ in 0..<20 {
            f.health.reportStall(.slow)
        }
        f.health.reportStall(.stalled)
        f.health.reportStall(.returned)
        await f.health.reportsDelivered()
        await f.settle()
        #expect(f.health.state == .healthy)
        #expect(f.unpaused == 1)
        f.remove()
    }

    /// Security negative test: any other failure needs the person's Resume.
    @Test func anotherFailureStaysFailed() async throws {
        for first in [true, false] {
            let f = try Fixture()
            await f.health.start()
            if first { await f.health.writeFailed("disk full") }
            await f.health.commitStalled(.stalled)
            if !first { await f.health.writeFailed("disk full") }
            await f.health.commitStalled(.returned)
            await f.settle()
            #expect(f.health.state.isFailed)
            #expect(f.unpaused == 0)
            f.remove()
        }
    }

    /// Soon after a healing the next one takes three good writes in a row.
    @Test func aSecondStallSoonAfterNeedsThreeGoodWrites() async throws {
        let f = try Fixture()
        await f.health.start()
        await f.stallAndReturn()
        #expect(f.written == 1)
        f.takes.withLock { $0 = [.zero, .zero, .seconds(3)] }
        await f.stallAndReturn()
        #expect(f.health.state == .healthy)
        #expect(f.written == 7)
        #expect(f.unpaused == 2)
        f.remove()
    }
}
