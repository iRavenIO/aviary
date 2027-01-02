import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway

/// A full queue makes the helper's reader wait; nothing is dropped, and an
/// unbind, a close or the gateway's stop lets a waiting reader go.
@Suite(.ownThreads) struct RecordSinkBackPressureTests {
    typealias Fixture = RecordSinkTests.Fixture

    /// Holds every commit until it is opened, so a test can keep a queue full.
    final class CommitGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let go = lock.withLock {
                    if opened { return true }
                    waiters.append(continuation)
                    return false
                }
                if go { continuation.resume() }
            }
        }

        func open() {
            let parked = lock.withLock {
                opened = true
                defer { waiters = [] }
                return waiters
            }
            for waiter in parked { waiter.resume() }
        }
    }

    /// A helper's reader: a plain thread that sends records one by one, like `RunGateway`'s.
    final class Reader: Sendable {
        let sent = Atomic<Int>(0)
        let done = Atomic<Bool>(false)

        init(count: Int, send: @escaping @Sendable (Int) -> Void) {
            let thread = Thread { [self] in
                for n in 1...count {
                    send(n)
                    self.sent.add(1, ordering: .sequentiallyConsistent)
                }
                self.done.store(true, ordering: .sequentiallyConsistent)
            }
            thread.start()
        }

        var isDone: Bool { done.load(ordering: .sequentiallyConsistent) }
        var count: Int { sent.load(ordering: .sequentiallyConsistent) }
    }

    static let runA = RecordSinkTests.runA
    static let runB = RecordSinkTests.runB
    static let vmA = RecordSinkTests.vmA
    static let vmB = RecordSinkTests.vmB
    static let limit = RecordSinkTests.quiet.maxQueuedRecordsPerVM

    static func connection(_ n: Int) -> GatewayRecord {
        GatewayRecord(
            helper: .netstack, message: .connection(RecordSinkTests.connection(UInt64(n))))
    }

    /// True when `condition` holds within `limit`.
    static func within(_ limit: Duration, _ condition: () -> Bool) async throws -> Bool {
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Waits a while and checks that `condition` stayed false all along.
    static func staysFalse(for span: Duration, _ condition: () -> Bool) async throws -> Bool {
        let end = ContinuousClock.now + span
        while ContinuousClock.now < end {
            if condition() { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return !condition()
    }

    @Test func aFloodOfTwentyTimesTheLimitLosesNoRecord() async throws {
        // The commits wait until the queue is full, so the flood meets a full queue for sure.
        let gate = CommitGate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let total = Self.limit * 20
        let sink = f.sink
        let reader = Reader(count: total) { n in
            sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(5)) { reader.count == Self.limit })
        #expect(try await Self.staysFalse(for: .milliseconds(200)) { reader.isDone })
        gate.open()
        #expect(try await Self.within(.seconds(30)) { reader.isDone })
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == total)
        #expect(f.sink.counters.released == 0)
        await f.remove()
    }

    @Test func theReaderWaitsOnAFullQueueAndGoesOnWhenItDrains() async throws {
        let gate = CommitGate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let sink = f.sink
        let reader = Reader(count: Self.limit + 1) { n in
            sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(5)) { reader.count == Self.limit })
        // The record past the limit waits; it is not dropped.
        #expect(try await Self.staysFalse(for: .milliseconds(300)) { reader.isDone })
        #expect(f.sink.counters.released == 0)
        gate.open()
        #expect(try await Self.within(.seconds(5)) { reader.isDone })
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == Self.limit + 1)
        #expect(f.sink.counters.released == 0)
        await f.remove()
    }

    @Test func anUnbindReleasesAWaitingReaderAsUnbound() async throws {
        let gate = CommitGate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let sink = f.sink
        let reader = Reader(count: Self.limit + 1) { n in
            sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(5)) { reader.count == Self.limit })
        let unbind = Task { await sink.unbind(vm: Self.vmA) }
        #expect(try await Self.within(.seconds(1)) { reader.isDone })
        gate.open()
        await unbind.value
        #expect(f.sink.counters.unbound == 1)
        #expect(f.sink.counters.released == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == Self.limit)
        await f.remove()
    }

    @Test func aCloseReleasesAWaitingReader() async throws {
        let gate = CommitGate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let sink = f.sink
        let reader = Reader(count: Self.limit + 1) { n in
            sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(5)) { reader.count == Self.limit })
        let close = Task { await sink.close() }
        #expect(try await Self.within(.seconds(1)) { reader.isDone })
        gate.open()
        await close.value
        #expect(f.sink.counters.released == 1)
        // A closed sink takes nothing more.
        sink.receive(vm: Self.vmA, record: Self.connection(100))
        #expect(f.sink.counters.released == 2)
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == Self.limit)
        await f.remove()
    }

    /// The gateway's stop lets its reader go within one second, while the VM is still bound.
    @Test func theGatewaysStopReleasesItsWaitingReader() async throws {
        let gate = CommitGate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let sink = f.sink
        let gateway = RunGateway(
            runID: "run-01abc", log: { _ in },
            records: { record in sink.receive(vm: Self.vmA, record: record) },
            onStopped: { _ in }, options: RunGatewayOptions())
        let reader = Reader(count: Self.limit + 1) { n in
            gateway.readerEvent(.netstack, .record(Self.connection(n).message))
        }
        #expect(try await Self.within(.seconds(5)) { reader.count == Self.limit })
        #expect(try await Self.staysFalse(for: .milliseconds(200)) { reader.isDone })
        let stop = Task { await gateway.stop() }
        #expect(try await Self.within(.seconds(1)) { reader.isDone })
        #expect(f.sink.counters.released == 1)
        #expect(f.logged.contains { $0.contains("records not kept") })
        gate.open()
        await stop.value
        await f.remove()
    }

    /// Security negative test: a helper of one VM that floods the sink cannot make it drop,
    /// or hold, another VM's records.
    @Test func aFloodingVMCannotMakeTheSinkDropAnotherVMsRecords() async throws {
        let gate = CommitGate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.bind(vm: Self.vmB, run: Self.runB)
        let sink = f.sink
        let flood = Self.limit * 20
        let attacker = Reader(count: flood) { n in
            sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(5)) { attacker.count == Self.limit })
        // While the attacker waits on its full queue, the other VM's reader is not held.
        let victim = Reader(count: Self.limit) { n in
            sink.receive(vm: Self.vmB, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(1)) { victim.isDone })
        #expect(!attacker.isDone)
        gate.open()
        #expect(try await Self.within(.seconds(30)) { attacker.isDone })
        await f.sink.flush()
        #expect(
            try await f.count(
                "SELECT COUNT(*) FROM connections WHERE runId = ?", [Self.runB.rawValue])
                == Self.limit)
        #expect(
            try await f.count(
                "SELECT COUNT(*) FROM connections WHERE runId = ?", [Self.runA.rawValue])
                == flood)
        #expect(f.sink.counters.released == 0)
        await f.remove()
    }

    // MARK: The log's state

    @Test func aFailedLogHoldsTheReaderUntilItRecovers() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.setLogState(.failed("disk I/O error"))
        let sink = f.sink
        let reader = Reader(count: 1) { n in sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.staysFalse(for: .milliseconds(300)) { reader.isDone })
        // A fast commit or anything else does not let it go; only the recovery does.
        f.sink.setLogState(.healthy)
        #expect(try await Self.within(.seconds(1)) { reader.isDone })
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        #expect(f.sink.counters.released == 0)
        await f.remove()
    }

    @Test func aSlowLogLetsOneRecordOfAVMWaitForABatchAtATime() async throws {
        let gate = CommitGate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.setLogState(.slow)
        let sink = f.sink
        let reader = Reader(count: 3) { n in sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(5)) { reader.count == 1 })
        #expect(try await Self.staysFalse(for: .milliseconds(300)) { reader.count > 1 })
        gate.open()
        #expect(try await Self.within(.seconds(5)) { reader.isDone })
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 3)
        await f.remove()
    }

    /// The gateway's stop lets a reader held by a failed log go; the record is kept.
    @Test func theGatewaysStopReleasesAReaderHeldByAFailedLog() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.setLogState(.failed("flush failed"))
        let sink = f.sink
        let gateway = RunGateway(
            runID: "run-01abc", log: { _ in },
            records: { record in sink.receive(vm: Self.vmA, record: record) },
            onStopped: { _ in }, options: RunGatewayOptions())
        let reader = Reader(count: 1) { n in
            gateway.readerEvent(.netstack, .record(Self.connection(n).message))
        }
        #expect(try await Self.staysFalse(for: .milliseconds(200)) { reader.isDone })
        let stop = Task { await gateway.stop() }
        #expect(try await Self.within(.seconds(1)) { reader.isDone })
        await stop.value
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        #expect(f.sink.counters.released == 0)
        await f.remove()
    }

    /// An unbind lets a reader held by a failed log go, as unbound.
    @Test func anUnbindReleasesAReaderHeldByAFailedLog() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.setLogState(.failed("flush failed"))
        let sink = f.sink
        let reader = Reader(count: 1) { n in sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.staysFalse(for: .milliseconds(200)) { reader.isDone })
        await f.sink.unbind(vm: Self.vmA)
        #expect(try await Self.within(.seconds(1)) { reader.isDone })
        #expect(f.sink.counters.unbound == 1)
        await f.remove()
    }

    /// A run whose project turned `failClosed` off is not held by a failed log.
    @Test func aFailOpenRunIsNotHeld() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.setFailOpen(vm: Self.vmA, true)
        #expect(f.sink.failOpenVMs == [Self.vmA])
        f.sink.setLogState(.failed("flush failed"))
        let sink = f.sink
        let reader = Reader(count: 3) { n in sink.receive(vm: Self.vmA, record: Self.connection(n))
        }
        #expect(try await Self.within(.seconds(1)) { reader.isDone })
        // The unbind ends the switch with the run.
        await f.sink.unbind(vm: Self.vmA)
        #expect(f.sink.failOpenVMs.isEmpty)
        await f.remove()
    }

    /// Security negative test: a row refused for its data is not a failure of the log, so a
    /// helper's record cannot pause every run; a failed transaction is.
    @Test func onlyAFailedTransactionIsALogFailure() async throws {
        let failures = HealthFailures()
        let f = try Fixture(onCommitFailure: { failures.add($0) })
        try await f.database.write { db in try db.execute(sql: "DROP TABLE exchanges") }
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.receive(
            vm: Self.vmA,
            record: GatewayRecord(
                helper: .proxy, message: .exchange(RecordSinkTests.exchange(1, connection: 1))))
        await f.sink.flush()
        #expect(f.sink.counters.failedRows == 1)
        #expect(failures.count == 0)
        try await f.database.close()
        f.sink.receive(vm: Self.vmA, record: Self.connection(2))
        await f.sink.flush()
        // The failed batch, and the failed write of its `row` loss event, are failures.
        #expect(failures.count >= 1)
        try? FileManager.default.removeItem(at: f.home)
    }

    final class HealthFailures: Sendable {
        private let list = Mutex<[String]>([])
        func add(_ reason: String) { list.withLock { $0.append(reason) } }
        var count: Int { list.withLock { $0.count } }
    }
}
