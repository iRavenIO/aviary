import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryGateway

/// Loss events of the record sink: each counter of
/// the sink becomes a chained `loss` event of its run, or an `install_log` entry for records
/// with no run.
@Suite struct RecordSinkLossTests {
    typealias T = RecordSinkTests

    /// A sink over a database in a fresh temporary home, never the real data folder.
    final class Fixture: Sendable {
        let home: URL
        let database: AviaryDatabase
        let sink: RecordSink
        let lines = Collected<String>()
        let installed = Collected<(String, Int)>()

        init(
            withoutBlobs: Bool = false,
            installLoss: RecordSink.InstallLossWriter? = nil
        ) throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-sink-loss-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            let lines = self.lines
            let installed = self.installed
            sink = RecordSink(
                database: database, limits: RecordSinkTests.quiet,
                log: { lines.append($0) }, onAlert: { _, _ in }, onCommitTime: { _ in },
                beforeCommit: nil,
                installLoss: installLoss ?? { db, run, what, span in
                    installed.append((what, span.count))
                    try RecordSink.installLogLoss(db, run, what, span)
                },
                withoutBlobs: withoutBlobs)
        }

        func remove() async {
            await sink.flush()
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        /// The `loss` events of `run`, as (what, count).
        func losses(_ run: RunID) async throws -> [(what: String, count: Int)] {
            try await database.read { db in
                try Event.fetchAll(
                    db, sql: "SELECT * FROM events WHERE runId = ? AND kind = 'loss' ORDER BY id",
                    arguments: [run.rawValue]
                ).compactMap { event in
                    guard case .object(let a)? = event.attrs, case .string(let what)? = a["what"],
                        case .int(let count)? = a["count"]
                    else { return nil }
                    #expect(LossEvent.violation(attrs: event.attrs) == nil)
                    return (what, Int(count))
                }
            }
        }

        func count(_ sql: String) async throws -> Int {
            try await database.read { try Int.fetchOne($0, sql: sql) ?? 0 }
        }
    }

    private func send(_ f: Fixture, _ vm: VMID, _ helper: GatewayHelper, _ m: GatewayRecordMessage)
    {
        f.sink.receive(vm: vm, record: T.record(helper, m))
    }

    // MARK: One event per counter

    @Test func aRecordNotKeptGivesAQueueLoss() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        await f.sink.close()
        send(f, T.vmA, .proxy, .connection(T.connection(1)))
        send(f, T.vmA, .proxy, .connection(T.connection(2)))
        #expect(f.sink.counters.released == 2)
        await f.sink.flush()
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["queue"] && losses.first?.count == 2)
        await f.remove()
    }

    @Test func aRowThatFailsGivesARowLoss() async throws {
        let f = try Fixture()
        try await f.database.write { try $0.execute(sql: "DROP TABLE exchanges") }
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, .exchange(T.exchange(1, connection: 1)))
        await f.sink.flush()
        #expect(f.sink.counters.failedRows == 1)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["row"] && losses.first?.count == 1)
        await f.remove()
    }

    @Test func aBlobWithNoFolderGivesABlobLoss() async throws {
        let f = try Fixture(withoutBlobs: true)
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(
            f, T.vmA, .proxy,
            .event(
                GatewayEvent(
                    ts: 1_700_000_000_000_000, kind: "assistant", origin: "response",
                    status: "ok", toolUseId: "", summary: "hello", attrs: [:], text: "body",
                    textCut: false)))
        await f.sink.flush()
        #expect(f.sink.counters.blobFailures == 1)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["blob"] && losses.first?.count == 1)
        await f.remove()
    }

    @Test func aDroppedCapturePartGivesACaptureLoss() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        // A part that does not start at 0 is dropped (CaptureJoin).
        send(
            f, T.vmA, .proxy,
            .capture(
                GatewayCapture(
                    exchange: 9, part: "request-body", seq: 1, data: [1, 2], last: false,
                    cut: false)))
        await f.sink.flush()
        #expect(f.sink.counters.captureDrops == 1)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["capture"] && losses.first?.count == 1)
        await f.remove()
    }

    @Test func dropKindsOverTheLimitGiveADropKindsLoss() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        let kinds = ["a", "b", "c", "d", "e", "f"].map {
            GatewayDropCounter(kind: $0, packets: 1, firstTs: 0, lastTs: 0)
        }
        send(f, T.vmA, .netstack, .dropCounters(kinds))
        await f.sink.flush()
        #expect(f.sink.counters.dropKindOverflow == 2)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["drop-kinds"] && losses.first?.count == 2)
        await f.remove()
    }

    @Test func unboundRecordsGoToTheInstallLogNotToARun() async throws {
        let f = try Fixture()
        for id in 1...3 { send(f, T.vmA, .proxy, .connection(T.connection(UInt64(id)))) }
        await f.sink.flush()
        #expect(f.installed.all.map(\.0) == ["unbound"] && f.installed.all.first?.1 == 3)
        #expect(
            try await f.count(
                "SELECT COUNT(*) FROM install_log WHERE kind = 'loss' AND run_id IS NULL") == 1)
        #expect(try await f.count("SELECT COUNT(*) FROM events") == 0)
        await f.remove()
    }

    @Test func aLossIsWrittenWithoutAFlush() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        let kinds = ["a", "b", "c", "d", "e"].map {
            GatewayDropCounter(kind: $0, packets: 1, firstTs: 0, lastTs: 0)
        }
        send(f, T.vmA, .netstack, .dropCounters(kinds))
        #expect(try await T.eventually { try await !f.losses(T.runA).isEmpty })
        await f.remove()
    }

    // MARK: Events written outside the sink

    private func eventLosses(_ f: Fixture, _ run: RunID) async throws -> [Event] {
        try await f.database.read { db in
            try Event.fetchAll(
                db,
                sql: "SELECT * FROM events WHERE runId = ? AND kind = 'loss' ORDER BY id",
                arguments: [run.rawValue])
        }
    }

    @Test func anEventLossIsWrittenWithNoGatewayTraffic() async throws {
        let f = try Fixture()
        try await insertRun(f, T.runA, "running", startedAt: 1)
        f.sink.noteEventLoss(run: T.runA, detail: "lifecycle: SQLite error 13")
        #expect(try await T.eventually { try await !f.losses(T.runA).isEmpty })
        let events = try await eventLosses(f, T.runA)
        #expect(LossEvent.violation(attrs: events.first?.attrs) == nil)
        guard case .object(let a)? = events.first?.attrs, case .string(let reason)? = a["reason"]
        else {
            Issue.record("no loss attributes")
            return
        }
        #expect(a["what"] == .string("event"))
        #expect(reason.contains("lifecycle: SQLite error 13"))
        await f.remove()
    }

    @Test func anEventLossOfADeletedRunGoesToTheInstallLog() async throws {
        let f = try Fixture()
        // The run's events are refused (its rows are gone): the install log keeps the loss.
        try await f.database.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER refuse_loss BEFORE INSERT ON events WHEN NEW.kind = 'loss'
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
        }
        f.sink.noteEventLoss(run: T.runA, detail: "system: gone")
        #expect(
            try await T.eventually {
                try await f.count(
                    "SELECT COUNT(*) FROM install_log WHERE kind = 'loss' AND run_id = '\(T.runA.rawValue)'"
                ) == 1
            })
        await f.remove()
    }

    @Test func aFailedLossWriteIsTriedAgainWithNoTraffic() async throws {
        let calls = Mutex(0)
        let f = try Fixture(installLoss: { db, run, what, span in
            // The first two writes fail with a storage fault; only a retry can write it.
            if calls.withLock({
                $0 += 1
                return $0
            }) <= 2 {
                throw DatabaseError(resultCode: .SQLITE_IOERR, message: "disk")
            }
            try RecordSink.installLogLoss(db, run, what, span)
        })
        try await f.database.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER refuse_loss BEFORE INSERT ON events WHEN NEW.kind = 'loss'
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
        }
        f.sink.noteEventLoss(run: T.runA, detail: "system: gone")
        #expect(
            try await T.eventually {
                try await f.count("SELECT COUNT(*) FROM install_log WHERE kind = 'loss'") == 1
            })
        #expect(calls.withLock { $0 } == 3)
        await f.remove()
    }

    // MARK: Security negatives

    /// A VM that floods records with no run writes one entry per write, not one per record.
    @Test func aFloodOfUnboundRecordsWritesOneEntry() async throws {
        let f = try Fixture()
        for id in 1...5000 { send(f, T.vmB, .proxy, .connection(T.connection(UInt64(id)))) }
        await f.sink.flush()
        #expect(f.sink.counters.unbound == 5000)
        #expect(try await f.count("SELECT COUNT(*) FROM install_log") == 1)
        #expect(f.installed.all.first?.1 == 5000)
        await f.remove()
    }

    /// One VM's losses never land in another run.
    @Test func aLossStaysInTheRunOfItsVM() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        f.sink.bind(vm: T.vmB, run: T.runB)
        let kinds = ["a", "b", "c", "d", "e"].map {
            GatewayDropCounter(kind: $0, packets: 1, firstTs: 0, lastTs: 0)
        }
        send(f, T.vmA, .netstack, .dropCounters(kinds))
        send(f, T.vmB, .netstack, .connection(T.connection(1)))
        await f.sink.flush()
        #expect(try await f.losses(T.runA).map(\.what) == ["drop-kinds"])
        #expect(try await f.losses(T.runB).isEmpty)
        await f.remove()
    }

    /// A loss whose row is refused is logged and let go: it never fails later writes, and it is
    /// not written again.
    @Test func aRefusedLossDoesNotBlockLaterWrites() async throws {
        let calls = Collected<Int>()
        let f = try Fixture(installLoss: { _, _, _, span in
            calls.append(span.count)
            throw DatabaseError(resultCode: .SQLITE_CONSTRAINT, message: "refused")
        })
        send(f, T.vmB, .proxy, .connection(T.connection(1)))
        await f.sink.flush()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, .connection(T.connection(2)))
        await f.sink.flush()
        await f.sink.flush()
        #expect(calls.all == [1])
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        #expect(f.lines.all.contains { $0.contains("a loss event was refused") })
        await f.remove()
    }

    /// A failed write of the log keeps the loss for the next write, with its count.
    @Test func aStorageFaultKeepsTheLoss() async throws {
        let fail = Mutex(true)
        let f = try Fixture(installLoss: { db, run, what, span in
            if fail.withLock({ $0 }) {
                throw DatabaseError(resultCode: .SQLITE_IOERR, message: "disk")
            }
            try RecordSink.installLogLoss(db, run, what, span)
        })
        send(f, T.vmB, .proxy, .connection(T.connection(1)))
        await f.sink.flush()
        send(f, T.vmB, .proxy, .connection(T.connection(2)))
        fail.withLock { $0 = false }
        await f.sink.flush()
        let body = try await f.database.read {
            try Data.fetchOne($0, sql: "SELECT body FROM install_log WHERE kind = 'loss'")
        }
        let text = body.map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(text.contains("\"count\":2"))
        #expect(try await f.count("SELECT COUNT(*) FROM install_log") == 1)
        await f.remove()
    }

    // MARK: Crash

    private func insertRun(_ f: Fixture, _ id: RunID, _ state: String, startedAt: Int64?)
        async throws
    {
        try await f.database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO runs (id, projectId, agentId, state, startedAt, cwd, argv,
                        filesystemMode, guestUser, networkMode)
                    VALUES (?, 'p', 'a', ?, ?, '/w', '[]', 'copy', 'agent', 'restricted')
                    """, arguments: [id.rawValue, state, startedAt])
        }
    }

    @Test func aCrashLeftRunGetsOneBatchLossOnce() async throws {
        let f = try Fixture()
        let runC = RunID(ulid: ULID(value: 3))
        let runD = RunID(ulid: ULID(value: 4))
        try await insertRun(f, T.runA, "running", startedAt: 100)
        try await insertRun(f, T.runB, "completed", startedAt: 100)
        try await insertRun(f, runC, "queued", startedAt: nil)
        try await insertRun(f, runD, "paused", startedAt: 200)
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, .connection(T.connection(1)))
        await f.sink.flush()
        let lastA = try await f.database.read {
            try Int64.fetchOne(
                $0, sql: "SELECT COALESCE(MAX(ts), 100) FROM events WHERE runId = ?",
                arguments: [T.runA.rawValue]) ?? 100
        }
        let now: Int64 = 1_800_000_000_000_000
        let runs = [T.runA, T.runB, runC, runD]
        func mark(_ at: Int64) async throws -> [RunID] {
            try await f.database.write { db in
                try runs.filter { try db.appendCrashLoss($0, now: at) }
            }
        }
        #expect(try await mark(now) == [T.runA, runD])
        // A second start (a crash during the first) adds nothing.
        #expect(try await mark(now + 1) == [])
        let events = try await f.database.read {
            try Event.fetchAll(
                $0, sql: "SELECT * FROM events WHERE kind = 'loss' ORDER BY runId")
        }
        #expect(events.count == 2)
        let a = try #require(events.first)
        #expect(LossEvent.violation(attrs: a.attrs) == nil)
        #expect(
            a.attrs
                == LossEvent.attrs(
                    what: "batch", count: 1, fromTs: lastA, toTs: now,
                    reason: RecordSink.crashLossReason))
        // A run with no stored event starts its span at its start time.
        if case .object(let d)? = events.last?.attrs { #expect(d["fromTs"] == .int(200)) }
        await f.remove()
    }

    // MARK: fixes

    private func capture(
        _ key: UInt64, _ part: String = "response-body", seq: Int, last: Bool = false
    ) -> GatewayRecordMessage {
        var c = GatewayCapture(
            exchange: key, part: part, seq: seq, data: [1, 2, 3], last: last, cut: false)
        if last {
            // The whole part: every chunk so far carried the same three bytes.
            let whole = Array(repeating: [UInt8]([1, 2, 3]), count: seq + 1).flatMap { $0 }
            c.size = UInt64(whole.count)
            c.sha384 = sha384Hex(whole)
        }
        return .capture(c)
    }

    private func exchange(_ id: UInt64, key: UInt64) -> GatewayRecordMessage {
        var e = T.exchange(id, connection: 1)
        e.captureKey = key
        return .exchange(e)
    }

    /// A part that began and never ended, and a capture key no part came for, are losses.
    @Test func aPartThatNeverEndsOrNeverComesIsACaptureLoss() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, capture(5, seq: 0))
        send(f, T.vmA, .proxy, exchange(1, key: 5))
        send(f, T.vmA, .proxy, exchange(2, key: 6))
        await f.sink.flush()
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["capture"] && losses.first?.count == 2)
        await f.remove()
    }

    /// The open parts of a run that ends are capture losses of that run.
    @Test func openPartsAtUnbindAreACaptureLoss() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, capture(5, seq: 0))
        send(f, T.vmA, .proxy, capture(5, "request-body", seq: 0))
        await f.sink.unbind(vm: T.vmA)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["capture"] && losses.first?.count == 2)
        await f.remove()
    }

    /// Security negative: chunks of exchanges that never began (no seq 0) keep no state and
    /// no file; each is a capture loss.
    @Test func inventedExchangeKeysKeepNoState() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        for key in 1...2000 { send(f, T.vmA, .proxy, capture(UInt64(key), seq: 1)) }
        await f.sink.flush()
        let spools = try DataFolder.open(home: f.home).blobs.appendingPathComponent(".spool")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: spools.path)) ?? []
        #expect(files.isEmpty)
        #expect(f.sink.captureState(vm: T.vmA).open == 0)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["capture"] && losses.first?.count == 2000)
        await f.remove()
    }

    /// The bytes of open exchanges are a running total that returns to zero.
    @Test func heldBytesReturnToZero() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, capture(5, seq: 0))
        #expect(f.sink.captureState(vm: T.vmA).bytes == 3)
        send(f, T.vmA, .proxy, capture(5, seq: 1, last: true))
        send(f, T.vmA, .proxy, exchange(1, key: 5))
        await f.sink.flush()
        #expect(f.sink.captureState(vm: T.vmA).bytes == 0)
        await f.remove()
    }

    /// A loss noted after `close` is still written.
    @Test func aLossAfterCloseIsWritten() async throws {
        let f = try Fixture()
        await f.sink.close()
        send(f, T.vmB, .proxy, .connection(T.connection(1)))
        #expect(
            try await T.eventually { try await f.count("SELECT COUNT(*) FROM install_log") == 1 })
        await f.remove()
    }

    /// A loss event the database refuses goes to the install log with its run.
    @Test func aRefusedLossEventGoesToTheInstallLog() async throws {
        let f = try Fixture()
        try await f.database.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER refuse_loss BEFORE INSERT ON events WHEN NEW.kind = 'loss'
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
        }
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(
            f, T.vmA, .netstack,
            .dropCounters(
                (1...5).map {
                    GatewayDropCounter(kind: "k\($0)", packets: 1, firstTs: 0, lastTs: 0)
                }))
        await f.sink.flush()
        #expect(
            try await f.count(
                "SELECT COUNT(*) FROM install_log WHERE kind = 'loss' AND run_id = '\(T.runA.rawValue)'"
            )
                == 1)
        await f.remove()
    }

    /// A repeated exchange record that brings a cut part writes its loss event.
    @Test func aRepeatedExchangeWithACutPartWritesItsLoss() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, exchange(1, key: 0))
        await f.sink.flush()
        var c = GatewayCapture(
            exchange: 7, part: "response-body", seq: 0, data: [1], last: true, cut: true)
        c.size = 1
        c.sha384 = sha384Hex([1])
        send(f, T.vmA, .proxy, .capture(c))
        send(f, T.vmA, .proxy, exchange(1, key: 7))
        await f.sink.flush()
        #expect(try await f.losses(T.runA).map(\.what) == ["capture"])
        await f.remove()
    }

    /// A part whose spool write failed is a blob loss; the batch and its other rows stay.
    @Test func aFailedSpoolIsABlobLossNotAFailedBatch() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, capture(5, seq: 0))
        let spools = try DataFolder.open(home: f.home).blobs.appendingPathComponent(".spool")
        for name in try FileManager.default.contentsOfDirectory(atPath: spools.path) {
            unlink(spools.appendingPathComponent(name).path)
        }
        send(f, T.vmA, .proxy, capture(5, seq: 1, last: true))
        send(f, T.vmA, .proxy, exchange(1, key: 5))
        send(f, T.vmA, .proxy, .connection(T.connection(1)))
        await f.sink.flush()
        #expect(f.sink.counters.failedRows == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 1)
        let seen = try await f.losses(T.runA)
        #expect(seen.map(\.what) == ["blob"], "\(seen)")
        await f.remove()
    }

    /// Re-check: chunks that come after their exchange was taken are counted once (by `take`)
    /// and open no spool file.
    @Test func lateChunksAfterTheExchangeAreNotCountedAgain() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, capture(5, seq: 0))
        send(f, T.vmA, .proxy, exchange(1, key: 5))
        send(f, T.vmA, .proxy, capture(5, seq: 1, last: true))
        send(f, T.vmA, .proxy, capture(5, "request-body", seq: 0))
        await f.sink.flush()
        let spools = try DataFolder.open(home: f.home).blobs.appendingPathComponent(".spool")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: spools.path)) ?? []
        #expect(files.isEmpty)
        await f.sink.unbind(vm: T.vmA)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["capture"] && losses.first?.count == 1)
        await f.remove()
    }

    /// A loss write that fails logs each loss with its count.
    @Test func aFailedLateLossWriteLogsItsCounts() async throws {
        let f = try Fixture(installLoss: { _, _, _, _ in
            throw DatabaseError(resultCode: .SQLITE_IOERR, message: "disk")
        })
        for id in 1...3 { send(f, T.vmB, .proxy, .connection(T.connection(UInt64(id)))) }
        await f.sink.flush()
        #expect(f.lines.all.contains { $0.contains("no run unbound 3") })
        await f.remove()
    }

    /// For a given-up exchange the proxy sends each begun part's `cut` last chunk
    /// after the exchange record. Each such part is one capture loss, and no spool file stays.
    @Test func aCutLastChunkAfterTheExchangeIsOneLossPerPart() async throws {
        let f = try Fixture()
        f.sink.bind(vm: T.vmA, run: T.runA)
        send(f, T.vmA, .proxy, capture(5, "request-body", seq: 0))
        send(f, T.vmA, .proxy, capture(5, "response-body", seq: 0))
        send(f, T.vmA, .proxy, exchange(1, key: 5))
        for part in ["request-body", "response-body"] {
            var c = GatewayCapture(
                exchange: 5, part: part, seq: 1, data: [], last: true, cut: true)
            c.size = 3
            c.sha384 = sha384Hex([1, 2, 3])
            send(f, T.vmA, .proxy, .capture(c))
        }
        await f.sink.flush()
        let spools = try DataFolder.open(home: f.home).blobs.appendingPathComponent(".spool")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: spools.path)) ?? []
        #expect(files.isEmpty)
        await f.sink.unbind(vm: T.vmA)
        let losses = try await f.losses(T.runA)
        #expect(losses.map(\.what) == ["capture"] && losses.first?.count == 2)
        await f.remove()
    }
}

extension RecordSinkLossTests {
    /// The retries ran out while the log failed; a Resume writes the kept losses with
    /// no gateway traffic.
    @Test func keptLossesAreWrittenAfterTheLogIsHealthyAgain() async throws {
        let calls = Mutex(0)
        let f = try Fixture(installLoss: { db, run, what, span in
            if calls.withLock({ n -> Int in
                n += 1
                return n
            }) <= RecordSink.maxLossRetries + 1 {
                throw DatabaseError(resultCode: .SQLITE_IOERR, message: "disk")
            }
            try RecordSink.installLogLoss(db, run, what, span)
        })
        // The run's loss events are refused, so the install log's writer is reached.
        try await f.database.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER refuse_loss BEFORE INSERT ON events WHEN NEW.kind = 'loss'
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
        }
        f.sink.setLogState(.failed("disk"))
        f.sink.noteEventLoss(run: T.runA, detail: "system: gone")
        // The first write and every retry fail; then nothing more is planned.
        #expect(try await T.eventually { calls.withLock { $0 } == RecordSink.maxLossRetries + 1 })
        #expect(try await f.count("SELECT COUNT(*) FROM install_log WHERE kind = 'loss'") == 0)
        f.sink.setLogState(.healthy)
        #expect(
            try await T.eventually {
                try await f.count("SELECT COUNT(*) FROM install_log WHERE kind = 'loss'") == 1
            })
        await f.remove()
    }
}
