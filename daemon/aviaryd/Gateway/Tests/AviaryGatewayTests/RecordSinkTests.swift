import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryGateway

@Suite struct RecordSinkTests {
    /// A sink over a database in a fresh temporary home, never the real data folder.
    private final class Fixture: Sendable {
        let home: URL
        let database: AviaryDatabase
        let sink: RecordSink
        let lines = Collected<String>()
        let alerts = Collected<(RunID, GatewayAlert)>()

        init(limits: RecordSink.Limits = RecordSinkTests.quiet) throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "aviary-record-sink-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            let lines = self.lines
            let alerts = self.alerts
            sink = RecordSink(
                database: database, limits: limits,
                log: { line in lines.append(line) },
                onAlert: { run, alert in alerts.append((run, alert)) })
        }

        func remove() async {
            await sink.flush()
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        var logged: [String] { lines.all }

        func count(_ sql: String, _ arguments: StatementArguments = []) async throws -> Int {
            try await database.read { try Int.fetchOne($0, sql: sql, arguments: arguments) ?? 0 }
        }

        func texts(_ sql: String, _ arguments: StatementArguments = []) async throws -> [String?] {
            try await database.read { db in
                guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else {
                    return []
                }
                return row.databaseValues.map { value -> String? in
                    switch value.storage {
                    case .null: return nil
                    case .int64(let i): return String(i)
                    case .double(let d): return String(d)
                    case .string(let s): return s
                    case .blob(let b): return b.base64EncodedString()
                    }
                }
            }
        }
    }

    /// Limits under which only an explicit flush, unbind or full batch writes.
    static let quiet = RecordSink.Limits(
        flushInterval: .seconds(3600), batchRecords: 1000, maxQueuedRecordsPerVM: 8,
        maxQueuedAlertsPerVM: 2, maxDropKindsPerVM: 4, overflowLogInterval: .seconds(3600))

    static let runA = RunID(ulid: ULID(value: 1))
    static let runB = RunID(ulid: ULID(value: 2))
    static let vmA: VMID = "vm-001"
    static let vmB: VMID = "vm-002"

    static func connection(_ id: UInt64, name: String = "example.com") -> GatewayConnection {
        GatewayConnection(
            id: id, startTs: 1_700_000_000_000_000, endTs: 1_700_000_000_500_000,
            networkProtocol: "https", visibility: "inspected", name: name,
            address: "198.18.0.5", port: 443, sni: name, alpn: "h2", bytesUp: 10, bytesDown: 20,
            packetsUp: 3, packetsDown: 4, status: "completed", ruleId: "rule-1", reason: "")
    }

    static func exchange(
        _ id: UInt64, connection: UInt64, path: String = "/v1/messages", reason: String = ""
    ) -> GatewayExchange {
        GatewayExchange(
            id: id, connectionId: connection, ts: 1_700_000_000_100_000, method: "POST",
            host: "api.example.com", path: path, status: 403, bytesUp: 100, bytesDown: 50,
            durationMs: 12, ruleId: "rule-2", decision: reason.isEmpty ? "allowed" : "blocked",
            reason: reason)
    }

    static func alert(_ n: UInt64 = 1) -> GatewayAlert {
        GatewayAlert(
            ts: 1_700_000_000_200_000, kind: "placeholder-misuse", host: "evil.example.net",
            slot: "anthropic", connectionId: n, exchangeId: n, detail: "placeholder sent elsewhere")
    }

    static func record(_ helper: GatewayHelper, _ message: GatewayRecordMessage) -> GatewayRecord {
        GatewayRecord(helper: helper, message: message)
    }

    @Test func eachRecordKindLandsInItsTableWithItsRun() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.bind(vm: Self.vmB, run: Self.runB)
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.netstack, .connection(Self.connection(1))))
        f.sink.receive(
            vm: Self.vmA,
            record: Self.record(
                .proxy, .exchange(Self.exchange(1, connection: 1, reason: "denied"))))
        f.sink.receive(
            vm: Self.vmA,
            record: Self.record(
                .netstack,
                .dropCounters([
                    GatewayDropCounter(kind: "udp", packets: 5, firstTs: 10, lastTs: 20)
                ])))
        f.sink.receive(vm: Self.vmA, record: Self.record(.injector, .alert(Self.alert())))
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .caCertificate("ignored")))
        await f.sink.flush()

        let a = Self.runA.rawValue
        #expect(
            try await f.texts(
                "SELECT runId, id, protocol, name, port, status, ruleId, reason FROM connections")
                == [
                    a, String(RecordSink.storedID(.netstack, 1)), "https", "example.com", "443",
                    "completed", "rule-1", nil,
                ])
        #expect(
            try await f.texts(
                """
                SELECT runId, connectionId, method, host, path, status, bytesUp, bytesDown,
                    durationMs, ruleId, blocked, reason, requestBlob, responseBlob FROM exchanges
                """)
                == [
                    a, String(RecordSink.storedID(.proxy, 1)), "POST", "api.example.com",
                    "/v1/messages", "403", "100", "50", "12", "rule-2", "1", "denied", nil, nil,
                ])
        #expect(
            try await f.texts("SELECT runId, kind, packets, firstTs, lastTs FROM drop_counters")
                == [a, "udp", "5", "10", "20"])
        #expect(
            try await f.texts("SELECT runId, id, kind, source, trust, status FROM events")
                == [a, "1", "alert", "host.gateway", "host", "blocked"])
        #expect(try await f.count("SELECT COUNT(*) FROM events_fts WHERE runId = ?", [a]) == 1)
        let alerts = f.alerts.all
        #expect(alerts.count == 1)
        #expect(alerts.first?.0 == Self.runA && alerts.first?.1 == Self.alert())
        for table in ["connections", "exchanges", "drop_counters", "events"] {
            #expect(
                try await f.count(
                    "SELECT COUNT(*) FROM \(table) WHERE runId = ?", [Self.runB.rawValue]) == 0)
        }
        #expect(f.sink.counters.writtenRows == 4)
        await f.remove()
    }

    @Test func twoHelpersWithTheSameConnectionNumberDoNotCollide() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.receive(
            vm: Self.vmA,
            record: Self.record(.netstack, .connection(Self.connection(7, name: "from.netstack"))))
        f.sink.receive(
            vm: Self.vmA,
            record: Self.record(.proxy, .connection(Self.connection(7, name: "from.proxy"))))
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.proxy, .exchange(Self.exchange(7, connection: 7))))
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.injector, .exchange(Self.exchange(7, connection: 7)))
        )
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 2)
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 2)
        #expect(
            try await f.texts(
                """
                SELECT connections.name FROM exchanges JOIN connections
                    ON connections.runId = exchanges.runId AND connections.id = exchanges.connectionId
                WHERE exchanges.id = ?
                """, [RecordSink.storedID(.proxy, 7)]) == ["from.proxy"])
        await f.remove()
    }

    @Test func anExchangeBeforeItsConnectionFindsItLater() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.proxy, .exchange(Self.exchange(3, connection: 9))))
        await f.sink.flush()
        f.sink.receive(
            vm: Self.vmA,
            record: Self.record(.proxy, .connection(Self.connection(9, name: "late.example"))))
        // A later record of the same connection replaces the first.
        var closed = Self.connection(9, name: "late.example")
        closed.status = "reset"
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(closed)))
        await f.sink.flush()
        #expect(
            try await f.texts(
                """
                SELECT connections.name, connections.status FROM exchanges JOIN connections
                    ON connections.runId = exchanges.runId AND connections.id = exchanges.connectionId
                """) == ["late.example", "reset"])
        await f.remove()
    }

    @Test func anUnboundVMWritesNothingAndLogsOnce() async throws {
        let f = try Fixture()
        for n in 1...5 {
            f.sink.receive(
                vm: Self.vmA,
                record: Self.record(.netstack, .connection(Self.connection(UInt64(n)))))
        }
        f.sink.receive(vm: Self.vmA, record: Self.record(.injector, .alert(Self.alert())))
        // A record after unbind is unbound too.
        f.sink.bind(vm: Self.vmB, run: Self.runB)
        await f.sink.unbind(vm: Self.vmB)
        f.sink.receive(
            vm: Self.vmB, record: Self.record(.netstack, .connection(Self.connection(1))))
        f.sink.receive(
            vm: Self.vmB, record: Self.record(.netstack, .connection(Self.connection(2))))
        await f.sink.flush()
        for table in ["connections", "exchanges", "drop_counters", "events"] {
            #expect(try await f.count("SELECT COUNT(*) FROM \(table)") == 0)
        }
        #expect(f.alerts.all.isEmpty)
        #expect(f.sink.counters.unbound == 8)
        #expect(f.logged.filter { $0.contains("vm-001") }.count == 1)
        #expect(f.logged.filter { $0.contains("vm-002") }.count == 1)
        await f.remove()
    }

    @Test func aFullQueueDropsTheNewestAndCountsThem() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.bind(vm: Self.vmB, run: Self.runB)
        for n in 1...12 {
            f.sink.receive(
                vm: Self.vmA,
                record: Self.record(.proxy, .exchange(Self.exchange(UInt64(n), connection: 1))))
        }
        // Alerts have their own queue, so a full record queue does not crowd them out.
        for n in 1...3 {
            f.sink.receive(
                vm: Self.vmA, record: Self.record(.injector, .alert(Self.alert(UInt64(n)))))
        }
        // Another VM's queue is its own.
        f.sink.receive(
            vm: Self.vmB, record: Self.record(.netstack, .connection(Self.connection(1))))
        #expect(f.sink.counters.overflow == 5)
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 8)
        // The oldest are kept and the newest dropped.
        #expect(
            try await f.count("SELECT MAX(id) FROM exchanges")
                == Int(RecordSink.storedID(.proxy, 8)))
        #expect(try await f.count("SELECT COUNT(*) FROM events") == 2)
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        #expect(f.logged.filter { $0.contains("queue full") }.count == 1)
        // Once written, the queue takes records again.
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.proxy, .exchange(Self.exchange(100, connection: 1))))
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 9)
        #expect(f.sink.counters.overflow == 5)
        await f.remove()
    }

    @Test func unbindWritesTheVMsRecordsBeforeItReturns() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        for n in 1...3 {
            f.sink.receive(
                vm: Self.vmA,
                record: Self.record(.netstack, .connection(Self.connection(UInt64(n)))))
        }
        f.sink.receive(vm: Self.vmA, record: Self.record(.injector, .alert(Self.alert())))
        await f.sink.unbind(vm: Self.vmA)
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 3)
        #expect(try await f.count("SELECT COUNT(*) FROM events") == 1)
        #expect(f.alerts.all.count == 1)
        await f.remove()
    }

    @Test func theTimerAndAFullBatchWriteWithoutAFlush() async throws {
        let timed = try Fixture(
            limits: RecordSink.Limits(
                flushInterval: .milliseconds(20), batchRecords: 1000, maxQueuedRecordsPerVM: 8,
                maxQueuedAlertsPerVM: 2, maxDropKindsPerVM: 4, overflowLogInterval: .seconds(60)))
        timed.sink.bind(vm: Self.vmA, run: Self.runA)
        timed.sink.receive(
            vm: Self.vmA, record: Self.record(.netstack, .connection(Self.connection(1))))
        #expect(
            try await Self.eventually {
                try await timed.count("SELECT COUNT(*) FROM connections") == 1
            })
        await timed.remove()

        let sized = try Fixture(
            limits: RecordSink.Limits(
                flushInterval: .seconds(3600), batchRecords: 4, maxQueuedRecordsPerVM: 8,
                maxQueuedAlertsPerVM: 2, maxDropKindsPerVM: 4, overflowLogInterval: .seconds(60)))
        sized.sink.bind(vm: Self.vmA, run: Self.runA)
        for n in 1...4 {
            sized.sink.receive(
                vm: Self.vmA,
                record: Self.record(.netstack, .connection(Self.connection(UInt64(n)))))
        }
        #expect(
            try await Self.eventually {
                try await sized.count("SELECT COUNT(*) FROM connections") == 4
            })
        await sized.remove()
    }

    @Test func dropCountersAreReplacedAndSummedOverHelpers() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        func drops(_ helper: GatewayHelper, _ counters: [(String, UInt64, Int64, Int64)]) {
            f.sink.receive(
                vm: Self.vmA,
                record: Self.record(
                    helper,
                    .dropCounters(
                        counters.map {
                            GatewayDropCounter(
                                kind: $0.0, packets: $0.1, firstTs: $0.2, lastTs: $0.3)
                        })))
        }
        drops(.netstack, [("udp", 5, 10, 20)])
        drops(.proxy, [("udp", 3, 5, 15)])
        drops(.netstack, [("udp", 10, 10, 30)])
        // The fifth (helper, kind) is over the limit of four and not kept.
        drops(.netstack, [("a", 1, 0, 0), ("b", 1, 0, 0), ("c", 1, 0, 0)])
        await f.sink.flush()
        #expect(
            try await f.texts(
                "SELECT packets, firstTs, lastTs FROM drop_counters WHERE kind = 'udp'")
                == ["13", "5", "30"])
        #expect(try await f.count("SELECT COUNT(*) FROM drop_counters") == 3)
        #expect(f.sink.counters.dropKindOverflow == 1)
        await f.remove()
    }

    @Test func aDatabaseErrorIsLoggedAndTheRestIsWritten() async throws {
        let f = try Fixture()
        try await f.database.write { db in
            try db.execute(sql: "DROP TABLE exchanges")
            try db.execute(sql: "DROP TABLE events")
        }
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(Self.connection(1))))
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.proxy, .exchange(Self.exchange(1, connection: 1))))
        f.sink.receive(vm: Self.vmA, record: Self.record(.injector, .alert(Self.alert())))
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(Self.connection(2))))
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 2)
        #expect(f.sink.counters.failedRows == 2)
        #expect(f.logged.filter { $0.contains("2 of 4 rows not written") }.count == 1)
        // The alert still reaches the run's notes.
        #expect(f.alerts.all.count == 1)

        // A failure of the whole transaction is logged too, and the sink goes on.
        try await f.database.close()
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(Self.connection(3))))
        await f.sink.flush()
        #expect(f.logged.filter { $0.contains("1 of 1 rows not written") }.count == 1)
        #expect(f.sink.counters.failedRows == 3)
        try? FileManager.default.removeItem(at: f.home)
    }

    @Test func hostileStringsAreStoredAsData() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let injection = "/x'); DROP TABLE exchanges; --\"\u{01}\u{1F}\u{7F}\t\r\n?q=%00"
        let path = injection + String(repeating: "a", count: 8192 - injection.utf8.count)
        #expect(path.utf8.count == GatewayWire.maxPathBytes)
        let reason = "it's \"blocked\"; DELETE FROM connections; \u{1B}[31m\u{0B}"
        f.sink.receive(
            vm: Self.vmA,
            record: Self.record(
                .proxy, .exchange(Self.exchange(1, connection: 1, path: path, reason: reason))))
        var c = Self.connection(1)
        c.reason = reason
        c.alpn = "h2'\"\u{02}"
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(c)))
        var a = Self.alert()
        a.detail = reason
        f.sink.receive(vm: Self.vmA, record: Self.record(.injector, .alert(a)))
        await f.sink.flush()
        #expect(try await f.texts("SELECT path, reason FROM exchanges") == [path, reason])
        #expect(try await f.texts("SELECT alpn, reason FROM connections") == [c.alpn, reason])
        #expect(try await f.texts("SELECT json_extract(attrs, '$.detail') FROM events") == [reason])
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        #expect(f.sink.counters.failedRows == 0)
        await f.remove()
    }

    @Test func theStoredIDKeepsTheHelperInTheLowBits() {
        #expect(RecordSink.storedID(.netstack, 1) == 5)
        #expect(RecordSink.storedID(.proxy, 1) == 6)
        #expect(RecordSink.storedID(.injector, 1) == 7)
        let largest = UInt64(GatewayWire.maxSafeInteger)
        #expect(RecordSink.storedID(.injector, largest) == Int64(largest) * 4 + 3)
    }

    /// Polls `condition` for up to five seconds.
    static func eventually(_ condition: @Sendable () async throws -> Bool) async throws -> Bool {
        for _ in 0..<250 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// A list that closures on other threads append to.
private final class Collected<T: Sendable>: Sendable {
    private let items = Mutex<[T]>([])
    func append(_ item: T) { items.withLock { $0.append(item) } }
    var all: [T] { items.withLock { $0 } }
}
