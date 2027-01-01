import AviaryKit
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryStorage

/// The clock that sleeps with the Mac, own long writes, a run-by-run reseal, the timer's
/// probe times and numbered evaluations, and the reporter's log line.
@Suite struct P2FixStorageTests {
    // MARK: 1. The real clock does not run while the Mac sleeps

    @Test func theRealClockIsTheSuspendingClock() {
        #expect(SystemCommitClock.Underlying.self == SuspendingClock.self)
    }

    // MARK: 2. Own long writes

    private final class Seen: Sendable {
        let pauses = Mutex(0)
        let states = Mutex<[LogHealthState]>([])
    }

    private func makeHealth(_ clock: StallClock, _ seen: Seen) throws -> (LogHealth, URL) {
        let home = try makeTemporaryHome()
        let folder = try DataFolder.open(home: home)
        let health = LogHealth(
            folder: folder, reserveBytes: 1 << 20, freeSpace: { 1 << 40 },
            pause: { _ in seen.pauses.withLock { $0 += 1 } }, unpause: {},
            writeFailureRecord: { _ in },
            onChange: { state in seen.states.withLock { $0.append(state) } }, clock: clock)
        return (health, home)
    }

    private func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }

    @Test func anOwnLongWriteHidesSlowAndPutsOffTheStall() async throws {
        let clock = StallClock()
        let seen = Seen()
        let (health, home) = try makeHealth(clock, seen)
        defer { try? FileManager.default.removeItem(at: home) }
        health.beginLongWrite()
        await health.commitStalled(.slow)
        await health.commitStalled(.stalled)
        #expect(health.state == .healthy)
        #expect(seen.pauses.withLock { $0 } == 0)
        // The write ends: the commit gets a fresh limit, and the log fails only after it.
        #expect(await stallEventually { clock.sleeperCount == 1 })
        health.endLongWrite()
        #expect(await stallEventually { clock.sleeperCount == 2 })
        await settle()
        #expect(health.state == .healthy)
        clock.advance(to: LogHealth.stallAfterLongWrite)
        #expect(await stallEventually { health.state == .failed(LogHealth.stalledReason) })
    }

    @Test func aCommitThatReturnsSoonAfterTheLongWriteIsForgiven() async throws {
        let clock = StallClock()
        let seen = Seen()
        let (health, home) = try makeHealth(clock, seen)
        defer { try? FileManager.default.removeItem(at: home) }
        health.beginLongWrite()
        await health.commitStalled(.stalled)
        #expect(await stallEventually { clock.sleeperCount == 1 })
        health.endLongWrite()
        #expect(await stallEventually { clock.sleeperCount == 2 })
        health.commitTime(.milliseconds(2))
        clock.advance(to: LogHealth.stallAfterLongWrite)
        #expect(await stallEventually { clock.sleeperCount == 1 })
        await settle()
        #expect(!health.state.isFailed)
    }

    @Test func aCommitThatReturnsDuringTheLongWriteIsForgiven() async throws {
        let clock = StallClock()
        let seen = Seen()
        let (health, home) = try makeHealth(clock, seen)
        defer { try? FileManager.default.removeItem(at: home) }
        health.beginLongWrite()
        await health.commitStalled(.stalled)
        health.commitTime(.seconds(40))
        health.endLongWrite()
        await settle()
        #expect(!health.state.isFailed)
    }

    @Test func theLimitDuringALongWriteIsFiveMinutes() async throws {
        let clock = StallClock()
        let seen = Seen()
        let (health, home) = try makeHealth(clock, seen)
        defer { try? FileManager.default.removeItem(at: home) }
        health.beginLongWrite()
        await health.commitStalled(.stalled)
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(299))
        await settle()
        #expect(!health.state.isFailed)
        clock.advance(to: .seconds(301))
        #expect(await stallEventually { health.state.isFailed })
    }

    @Test func withoutAMarkTheStallFailsAtOnce() async throws {
        let clock = StallClock()
        let seen = Seen()
        let (health, home) = try makeHealth(clock, seen)
        defer { try? FileManager.default.removeItem(at: home) }
        await health.commitStalled(.stalled)
        #expect(health.state == .failed("a write did not return"))
    }

    @Test func aMarkOpenedBeforeTheWiringIsReplayed() {
        let mark = LongWriteMark()
        mark.begin()
        let begins = Mutex(0)
        let ends = Mutex(0)
        mark.connect(begin: { begins.withLock { $0 += 1 } }, end: { ends.withLock { $0 += 1 } })
        #expect(begins.withLock { $0 } == 1)
        mark.end()
        #expect(ends.withLock { $0 } == 1)
        #expect(mark.depth == 0)
    }

    @Test func theMarkClosesWhenTheBodyThrows() async {
        struct Boom: Error {}
        let mark = LongWriteMark()
        _ = try? await mark.scope { () async throws -> Int in
            #expect(mark.depth == 1)
            throw Boom()
        }
        #expect(mark.depth == 0)
    }

    @Test func aRunDeleteOpensAndClosesTheMark() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let database = try AviaryDatabase(folder: folder)
        let mark = LongWriteMark()
        let log = Mutex<[String]>([])
        mark.connect(
            begin: { log.withLock { $0.append("begin") } },
            end: { log.withLock { $0.append("end") } })
        let id = RunID(generator: ULIDGenerator())
        try await database.write {
            try $0.insertRun(
                Run(
                    id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
        }
        let deleter = RunDelete(
            database: database, store: BlobStore(folder: folder), data: folder, longWrite: mark)
        try await deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        #expect(log.withLock { $0 } == ["begin", "end"])
        try await database.close()
    }

    // MARK: 2. A reseal writes one run per transaction

    private final class CommitCounter: TransactionObserver, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var commits: Int { lock.withLock { count } }
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
        func databaseDidChange(with event: DatabaseEvent) {}
        func databaseDidCommit(_ db: Database) { lock.withLock { count += 1 } }
        func databaseDidRollback(_ db: Database) {}
    }

    @Test func aResealWritesOneRunPerTransaction() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            for _ in 0..<3 {
                let id = RunID(generator: ULIDGenerator())
                try db.insertRun(
                    Run(
                        id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
                try db.appendEvent(
                    Event(
                        runId: id, id: 0, ts: 1, kind: .net, source: .hostGateway,
                        trust: .host, summary: "e", status: .ok))
            }
        }
        let counter = CommitCounter()
        try await database.write { $0.add(transactionObserver: counter) }
        let result = try await Seals.resealAll(keys: keys, ts: 50, database: database)
        #expect(result.sealed == 4 && result.skipped.isEmpty && result.installSkipped == nil)
        // Three runs and the installation log: one commit each.
        #expect(counter.commits >= 4)
        try await database.close()
    }

    // MARK: 7 and 8. The timer

    private final class Counts: @unchecked Sendable {
        private let lock = NSLock()
        private var live: [Int] = []
        private var reads = 0
        private var times: [Duration] = []
        func queue(_ values: [Int]) { lock.withLock { live = values } }
        func nextLive() -> Int {
            lock.withLock {
                reads += 1
                return live.isEmpty ? 0 : (live.count > 1 ? live.removeFirst() : live[0])
            }
        }
        func probeTime(_ d: Duration) { lock.withLock { times.append(d) } }
        var probeTimes: [Duration] { lock.withLock { times } }
    }

    @Test func everyProbeThatReturnsReportsItsDuration() async throws {
        let clock = StallClock()
        let counts = Counts()
        counts.queue([1])
        let timer = LogHealthTimer(
            clock: clock, interval: .seconds(5), stallLimit: .seconds(10),
            liveRuns: { counts.nextLive() }, checkDisk: {}, probe: {},
            onStall: { _ in }, onProbeTime: { counts.probeTime($0) })
        await timer.evaluate()
        for step in 1...2 {
            #expect(await stallEventually { clock.sleeperCount == 1 })
            clock.advance(to: .seconds(5 * step))
            #expect(await stallEventually { counts.probeTimes.count == step })
        }
        // A fast probe on an idle gateway: its short duration is what ends `slow`.
        #expect(counts.probeTimes.allSatisfy { $0 < .seconds(1) })
        timer.stop()
    }

    @Test func aProbeThatFailedReportsNoTime() async throws {
        struct Boom: Error {}
        let clock = StallClock()
        let counts = Counts()
        counts.queue([1])
        let probes = Mutex(0)
        let timer = LogHealthTimer(
            clock: clock, interval: .seconds(5), stallLimit: .seconds(10),
            liveRuns: { counts.nextLive() }, checkDisk: {},
            probe: {
                let n = probes.withLock { count in
                    count += 1
                    return count
                }
                if n == 1 { throw Boom() }
            },
            onStall: { _ in }, onProbeTime: { counts.probeTime($0) })
        await timer.evaluate()
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(5))
        #expect(await stallEventually { probes.withLock { $0 } == 1 })
        await settle()
        #expect(counts.probeTimes.isEmpty)
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(10))
        // The next probe succeeds and is the only one that reports.
        #expect(await stallEventually { counts.probeTimes.count == 1 })
        #expect(probes.withLock { $0 } == 2)
        timer.stop()
    }

    @Test func aProbeThatWasSlowReportsItsLongDurationWhenItReturns() async throws {
        let clock = StallClock()
        let counts = Counts()
        counts.queue([1])
        let gate = LogHealthTimerLateGate()
        let begun = Mutex(false)
        let timer = LogHealthTimer(
            clock: clock, interval: .seconds(5), stallLimit: .seconds(10),
            liveRuns: { counts.nextLive() }, checkDisk: {},
            probe: {
                begun.withLock { $0 = true }
                await gate.wait()
            },
            onStall: { _ in }, onProbeTime: { counts.probeTime($0) })
        await timer.evaluate()
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(5))
        // The sleeper that just woke may still be counted, so the probe itself says that it began.
        #expect(await stallEventually { begun.withLock { $0 } })
        clock.advance(to: .seconds(12))
        gate.release()
        // The tick at 12 seconds may start a second probe, which reports at once.
        #expect(await stallEventually { !counts.probeTimes.isEmpty })
        #expect(counts.probeTimes.first! >= .seconds(7))
        timer.stop()
    }

    @Test func aStaleEvaluationIsDropped() async throws {
        let clock = StallClock()
        let first = LogHealthTimerLateGate()
        let calls = Mutex(0)
        let timer = LogHealthTimer(
            clock: clock, interval: .seconds(5),
            liveRuns: {
                let call = calls.withLock { n -> Int in
                    n += 1
                    return n
                }
                // The first look is slow and sees a run; the second is quick and sees none.
                if call == 1 {
                    await first.wait()
                    return 1
                }
                return 0
            },
            checkDisk: {}, onStall: { _ in })
        let older = Task { await timer.evaluate() }
        #expect(await stallEventually { calls.withLock { $0 } == 1 })
        await timer.evaluate()
        first.release()
        await older.value
        #expect(!timer.isRunning)
    }

    @Test func theTimerLooksAgainWhenItsLoopEndsByItself() async throws {
        let clock = StallClock()
        let counts = Counts()
        // evaluate: 1 (loop starts); the tick sees 0 (loop ends); the second look sees 1.
        counts.queue([1, 0, 1])
        let timer = LogHealthTimer(
            clock: clock, interval: .seconds(5), liveRuns: { counts.nextLive() },
            checkDisk: {}, onStall: { _ in })
        await timer.evaluate()
        #expect(timer.isRunning)
        #expect(await stallEventually { clock.sleeperCount == 1 })
        clock.advance(to: .seconds(5))
        // A new loop sleeps again.
        #expect(await stallEventually { clock.sleeperCount == 1 && timer.isRunning })
        timer.stop()
    }

    // MARK: 9. The reporter's log

    @Test func everyReportLeavesALogLine() {
        let lines = Mutex<[String]>([])
        let reporter = EventLossReporter(log: { line in lines.withLock { $0.append(line) } })
        let run = RunID(generator: ULIDGenerator())
        // Before the wiring, and after it.
        reporter.eventNotWritten(
            run: run, kind: "system", error: AviaryError(.internal, message: "no"))
        reporter.connect(health: { _ in }, loss: { _, _ in })
        reporter.eventNotWritten(
            run: run, kind: "gap", error: AviaryError(.internal, message: "no"))
        let seen = lines.withLock { $0 }
        #expect(seen.count == 2)
        #expect(seen.allSatisfy { $0.contains(run.rawValue) })
    }

    @Test func aWriteFaultReachesTheHealthButMakesNoLoss() {
        let reporter = EventLossReporter()
        let health = Mutex(0)
        let losses = Mutex(0)
        reporter.writeFault(
            what: "run records", error: DatabaseError(resultCode: .SQLITE_FULL, message: "full"))
        reporter.connect(
            health: { _ in health.withLock { $0 += 1 } },
            loss: { _, _ in losses.withLock { $0 += 1 } })
        reporter.writeFault(
            what: "run records", error: DatabaseError(resultCode: .SQLITE_IOERR, message: "io"))
        reporter.writeFault(
            what: "run records",
            error: DatabaseError(resultCode: .SQLITE_CONSTRAINT, message: "no"))
        #expect(health.withLock { $0 } == 2)
        #expect(losses.withLock { $0 } == 0)
    }
}

/// A gate a test opens by hand.
final class LogHealthTimerLateGate: @unchecked Sendable {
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
