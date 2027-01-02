import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryGateway

/// Regression tests of the record sink.
@Suite(.timeLimit(.minutes(1))) struct RecordSinkReviewFixTests {
    typealias Fixture = RecordSinkTests.Fixture
    typealias Gate = RecordSinkBackPressureTests.CommitGate
    typealias Reader = RecordSinkBackPressureTests.Reader

    static let runA = RecordSinkTests.runA
    static let runB = RecordSinkTests.runB
    static let vmA = RecordSinkTests.vmA
    static let vmB = RecordSinkTests.vmB
    static let limit = RecordSinkTests.quiet.maxQueuedRecordsPerVM

    static func connection(_ n: Int, name: String = "example.com") -> GatewayRecord {
        GatewayRecord(
            helper: .netstack,
            message: .connection(RecordSinkTests.connection(UInt64(n), name: name)))
    }

    static func within(_ limit: Duration, _ condition: () -> Bool) async throws -> Bool {
        try await RecordSinkBackPressureTests.within(limit, condition)
    }

    static func staysFalse(for span: Duration, _ condition: () -> Bool) async throws -> Bool {
        try await RecordSinkBackPressureTests.staysFalse(for: span, condition)
    }

    /// A flag closures can share.
    final class Flag: Sendable {
        private let atomic = Atomic<Bool>(false)
        var value: Bool { atomic.load(ordering: .sequentiallyConsistent) }
        func set() { atomic.store(true, ordering: .sequentiallyConsistent) }
    }

    /// Each commit failure the sink reports.
    final class Failures: Sendable {
        private let list = Mutex<[String]>([])
        func add(_ line: String) { list.withLock { $0.append(line) } }
        var all: [String] { list.withLock { $0 } }
    }

    // MARK: -

    /// Security negative test: a helper of one VM that sends without pause cannot hold the
    /// unbind of another VM; it returns while that traffic still runs. The 30 s limit only
    /// catches the hang.
    @Test func anUnbindReturnsWhileAnotherVMsSteadyTrafficGoesOn() async throws {
        let f = try Fixture(beforeCommit: { try? await Task.sleep(for: .milliseconds(2)) })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.bind(vm: Self.vmB, run: Self.runB)
        let sink = f.sink
        let stop = Flag()
        let stopped = Flag()
        let flood = Thread {
            var n = 0
            while !stop.value {
                n += 1
                sink.receive(vm: Self.vmB, record: Self.connection(n))
            }
            stopped.set()
        }
        flood.start()
        for n in 1...Self.limit { sink.receive(vm: Self.vmA, record: Self.connection(n)) }
        try await Task.sleep(for: .milliseconds(50))
        let unbound = Flag()
        let unbind = Task {
            await sink.unbind(vm: Self.vmA)
            unbound.set()
        }
        let inTime = try await Self.within(.seconds(30)) { unbound.value }
        #expect(!stopped.value)
        stop.set()
        #expect(try await Self.within(.seconds(10)) { stopped.value })
        await unbind.value
        #expect(inTime)
        #expect(
            try await f.count(
                "SELECT COUNT(*) FROM connections WHERE runId = ?", [Self.runA.rawValue])
                == Self.limit)
        await f.remove()
    }

    // MARK: -

    /// Security negative test: a blob that cannot be written fails its batch and reaches the
    /// log health; the event is not stored without its body.
    @Test func aFailedBlobIsALogFailure() async throws {
        let failures = Failures()
        let f = try Fixture(onCommitFailure: { failures.add($0) })
        let blobs = try DataFolder.open(home: f.home).blobs
        #expect(chmod(blobs.path, 0o500) == 0)
        defer { chmod(blobs.path, 0o700) }
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let event = GatewayEvent(
            ts: 1_700_000_000_000_000, kind: "assistant", origin: "response", status: "ok",
            toolUseId: "", summary: "hello", attrs: [:], text: "the body", textCut: false)
        f.sink.receive(vm: Self.vmA, record: GatewayRecord(helper: .proxy, message: .event(event)))
        await f.sink.flush()
        #expect(failures.all.count == 1)
        // Only the `row` loss event of the failed batch is stored, never the event.
        #expect(try await f.count("SELECT COUNT(*) FROM events WHERE kind != 'loss'") == 0)
        #expect(
            try await f.count(
                "SELECT COUNT(*) FROM events WHERE kind = 'loss' AND attrs LIKE '%\"row\"%'") == 1)
        #expect(f.logged.contains { $0.contains("rows not written") })
        chmod(blobs.path, 0o700)
        await f.remove()
    }

    // MARK: -

    /// Security negative test: a full database on one row fails the batch and reaches the log
    /// health, instead of counting as one row refused for its data.
    @Test func aDiskFullOnARowIsALogFailure() async throws {
        let failures = Failures()
        let f = try Fixture(onCommitFailure: { failures.add($0) })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        try await f.database.write { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            try db.execute(sql: "PRAGMA max_page_count = \(pages)")
        }
        let sink = f.sink
        let name = String(repeating: "x", count: 2000)
        let reader = Reader(count: 200) { n in
            sink.receive(vm: Self.vmA, record: Self.connection(n, name: "\(n).\(name)"))
        }
        #expect(try await Self.within(.seconds(20)) { reader.isDone })
        await f.sink.flush()
        #expect(!failures.all.isEmpty)
        #expect(failures.all.first?.contains("full") == true)
        await f.remove()
    }

    /// A batch that fails on a full database leaves no blob file that no run owns.
    @Test func aFailedBatchLeavesNoBlobFile() async throws {
        let failures = Failures()
        let f = try Fixture(onCommitFailure: { failures.add($0) })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        try await f.database.write { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            try db.execute(sql: "PRAGMA max_page_count = \(pages)")
        }
        let sink = f.sink
        let reader = Reader(count: 40) { n in
            let event = GatewayEvent(
                ts: 1_700_000_000_000_000, kind: "assistant", origin: "response", status: "ok",
                toolUseId: "", summary: "hello", attrs: [:],
                text: "\(n) " + String(repeating: "body \(n) ", count: 2_000), textCut: false)
            sink.receive(
                vm: Self.vmA, record: GatewayRecord(helper: .proxy, message: .event(event)))
        }
        #expect(try await Self.within(.seconds(30)) { reader.isDone })
        await f.sink.flush()
        #expect(!failures.all.isEmpty)
        // Every blob file left has a reference.
        let blobs = try DataFolder.open(home: f.home).blobs
        let all = FileManager.default.enumerator(atPath: blobs.path)?.allObjects as? [String]
        let files = (all ?? []).filter { $0.hasSuffix(".lz4") }
        let referenced = try await f.count("SELECT COUNT(DISTINCT sha) FROM blob_refs")
        #expect(files.count == referenced)
        await f.remove()
    }

    // MARK: -

    /// Security negative test: a released reader (the gateway stops) still waits for room, so
    /// the helpers' last records are kept, not dropped.
    @Test func aReleasedReaderStillWaitsForRoomAndKeepsItsRecord() async throws {
        let gate = Gate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let sink = f.sink
        let release = RecordRelease()
        let reader = Reader(count: Self.limit + 1) { n in
            RecordRelease.$current.withValue(release) {
                sink.receive(vm: Self.vmA, record: Self.connection(n))
            }
        }
        #expect(try await Self.within(.seconds(30)) { reader.count == Self.limit })
        release.release()
        #expect(try await Self.staysFalse(for: .milliseconds(300)) { reader.isDone })
        gate.open()
        #expect(try await Self.within(.seconds(30)) { reader.isDone })
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == Self.limit + 1)
        #expect(f.sink.counters.released == 0)
        await f.remove()
    }

    /// Past the drain limit (`expire`) a reader on a full queue goes, and the record is counted.
    @Test func anExpiredReaderGoesAndItsRecordIsCounted() async throws {
        let gate = Gate()
        let f = try Fixture(beforeCommit: { await gate.wait() })
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let sink = f.sink
        let release = RecordRelease()
        let reader = Reader(count: Self.limit + 1) { n in
            RecordRelease.$current.withValue(release) {
                sink.receive(vm: Self.vmA, record: Self.connection(n))
            }
        }
        #expect(try await Self.within(.seconds(30)) { reader.count == Self.limit })
        release.expire()
        #expect(try await Self.within(.seconds(30)) { reader.isDone })
        #expect(f.sink.counters.released == 1)
        gate.open()
        await f.remove()
    }

    /// A released reader is not held by a failed log (the rule still holds at the stop).
    @Test func aReleasedReaderIsNotHeldByAFailedLog() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.setLogState(.failed("disk I/O error"))
        let sink = f.sink
        let release = RecordRelease()
        release.release()
        let reader = Reader(count: 1) { n in
            RecordRelease.$current.withValue(release) {
                sink.receive(vm: Self.vmA, record: Self.connection(n))
            }
        }
        #expect(try await Self.within(.seconds(30)) { reader.isDone })
        await f.remove()
    }
}
