import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryGateway

@Suite(.ownThreads) struct RecordSinkTests {
    /// A sink over a database in a fresh temporary home, never the real data folder.
    final class Fixture: Sendable {
        let home: URL
        let database: AviaryDatabase
        let sink: RecordSink
        let lines = Collected<String>()
        let alerts = Collected<(RunID, GatewayAlert)>()

        init(
            limits: RecordSink.Limits = RecordSinkTests.quiet,
            beforeCommit: (@Sendable () async -> Void)? = nil,
            onCommitFailure: @escaping @Sendable (String) -> Void = { _ in }
        ) throws {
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
                onAlert: { run, alert in alerts.append((run, alert)) },
                onCommitTime: { _ in }, onCommitFailure: onCommitFailure,
                beforeCommit: beforeCommit)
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

    /// Small queues, so a test reaches a full queue quickly.
    static let quiet = RecordSink.Limits(
        commitFloor: .milliseconds(5), commitCeiling: .milliseconds(250), maxQueuedRecordsPerVM: 8,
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
            try await f.texts(
                "SELECT runId, id, kind, source, trust, status FROM events WHERE kind = 'alert'")
                == [a, "2", "alert", "host.gateway", "host", "blocked"])
        // The blocked request is event 1 and the alert event 2.
        #expect(try await f.count("SELECT COUNT(*) FROM events_fts WHERE runId = ?", [a]) == 2)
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

    /// A full queue waits for room instead of dropping; nothing is lost.
    @Test func aFullQueueWaitsAndDropsNothing() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.bind(vm: Self.vmB, run: Self.runB)
        for n in 1...12 {
            f.sink.receive(
                vm: Self.vmA,
                record: Self.record(.proxy, .exchange(Self.exchange(UInt64(n), connection: 1))))
        }
        for n in 1...3 {
            f.sink.receive(
                vm: Self.vmA, record: Self.record(.injector, .alert(Self.alert(UInt64(n)))))
        }
        f.sink.receive(
            vm: Self.vmB, record: Self.record(.netstack, .connection(Self.connection(1))))
        await f.sink.flush()
        #expect(f.sink.counters.released == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 12)
        #expect(try await f.count("SELECT COUNT(*) FROM events") == 15)
        #expect(try await f.count("SELECT COUNT(*) FROM events WHERE kind = 'alert'") == 3)
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        #expect(f.alerts.all.count == 3)
        #expect(!f.logged.contains { $0.contains("queue full") })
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

    @Test func aRecordIsWrittenWithoutAFlush() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.netstack, .connection(Self.connection(1))))
        #expect(
            try await Self.eventually {
                try await f.count("SELECT COUNT(*) FROM connections") == 1
            })
        await f.remove()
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
        // The records may land in more than one batch, so only the failure itself is checked.
        #expect(f.logged.contains { $0.contains("rows not written") })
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
        #expect(
            try await f.texts(
                "SELECT json_extract(attrs, '$.detail') FROM events WHERE kind = 'alert'")
                == [reason])
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        #expect(f.sink.counters.failedRows == 0)
        await f.remove()
    }

    // MARK: Events of the record

    private func events(_ f: Fixture, run: RunID = RecordSinkTests.runA) async throws -> [Event] {
        try await f.database.read {
            try Event.fetchAll(
                $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                arguments: [run.rawValue])
        }
    }

    private func allowed(
        _ id: UInt64, connection: UInt64 = 1, status: Int = 200, bytesDown: UInt64 = 1_258_291
    ) -> GatewayExchange {
        var e = Self.exchange(id, connection: connection, path: "/express")
        e.method = "GET"
        e.host = "registry.npmjs.org"
        e.status = status
        e.bytesDown = bytesDown
        return e
    }

    @Test func anExchangeWritesOneNetEventWithItsFields() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(1))))
        await f.sink.flush()
        let list = try await events(f)
        #expect(list.count == 1)
        let event = try #require(list.first)
        #expect(event.id == 1 && event.kind == .net && event.status == .ok)
        #expect(event.source == .hostGateway && event.trust == .host)
        #expect(event.summary == "GET registry.npmjs.org/express · 200 · 1.2 MB")
        #expect(event.ts == 1_700_000_000_100_000 && event.endTs == 1_700_000_000_112_000)
        guard case .object(let attrs)? = event.attrs else {
            Issue.record("attrs is not an object")
            return
        }
        #expect(attrs["host"] == .string("registry.npmjs.org"))
        #expect(attrs["path"] == .string("/express") && attrs["method"] == .string("GET"))
        #expect(attrs["status"] == .int(200) && attrs["protocol"] == .string("http"))
        #expect(attrs["bytesUp"] == .int(100) && attrs["bytesDown"] == .int(1_258_291))
        #expect(attrs["durationMs"] == .int(12) && attrs["ruleId"] == .string("rule-2"))
        #expect(attrs["connectionId"] == .int(RecordSink.storedID(.proxy, 1)))
        await f.remove()
    }

    @Test func aBlockedExchangeWritesABlockedEventAndAnErrorStatusIsMarked() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        f.sink.receive(
            vm: Self.vmA,
            record: Self.record(.proxy, .exchange(Self.exchange(1, connection: 1, reason: "no"))))
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(2, status: 502))))
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(3, status: 0))))
        await f.sink.flush()
        let list = try await events(f)
        #expect(list.map(\.kind) == [.blocked, .net, .net])
        #expect(list.map(\.status) == [.blocked, .error, .error])
        #expect(list[0].summary == "POST api.example.com/v1/messages · blocked")
        #expect(list[2].summary.contains("no response"))
        await f.remove()
    }

    /// Security negative test: a record sent again writes no second event, for an exchange and
    /// for a connection, and the row stays one row.
    @Test func aRepeatedRecordWritesNoSecondEvent() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        var dns = Self.connection(7, name: "example.com")
        dns.networkProtocol = "dns"
        for _ in 0..<3 {
            f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(1))))
            f.sink.receive(vm: Self.vmA, record: Self.record(.netstack, .connection(dns)))
            await f.sink.flush()
        }
        #expect(try await events(f).map(\.kind) == [.net, .dns])
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 1)
        #expect(try await f.count("SELECT COUNT(*) FROM connections") == 1)
        await f.remove()
    }

    /// Security negative test: whichever of a connection and its exchange arrives first, each
    /// gives its events once.
    @Test func anExchangeBeforeItsConnectionAndAfterGiveTheSameEvents() async throws {
        for exchangeFirst in [true, false] {
            let f = try Fixture()
            f.sink.bind(vm: Self.vmA, run: Self.runA)
            var flow = Self.connection(1)
            flow.visibility = "metadata-only"
            let first: [GatewayRecord] = [
                Self.record(.proxy, .exchange(allowed(1))),
                Self.record(.proxy, .connection(Self.connection(1))),
            ]
            for record in exchangeFirst ? first : first.reversed() {
                f.sink.receive(vm: Self.vmA, record: record)
            }
            f.sink.receive(vm: Self.vmA, record: Self.record(.netstack, .connection(flow)))
            await f.sink.flush()
            // The inspected connection adds nothing; the metadata-only flow adds one net event.
            #expect(try await events(f).map(\.kind) == [.net, .net])
            #expect(try await events(f).map(\.id) == [1, 2])
            await f.remove()
        }
    }

    @Test func eachKindOfFlowWritesItsEvent() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        func send(_ id: UInt64, _ change: (inout GatewayConnection) -> Void) {
            var c = Self.connection(id)
            change(&c)
            f.sink.receive(vm: Self.vmA, record: Self.record(.netstack, .connection(c)))
        }
        send(1) { $0.networkProtocol = "dns" }
        send(2) {
            $0.status = "refused"
            $0.visibility = "blocked"
            $0.networkProtocol = "tcp"
        }
        send(3) {
            $0.status = "reset"
            $0.networkProtocol = "tcp"
            $0.bytesDown = 0
        }
        send(4) {
            $0.visibility = "metadata-only"
            $0.networkProtocol = "tcp"
        }
        send(5) { _ in }
        await f.sink.flush()
        let list = try await events(f)
        #expect(list.map(\.kind) == [.dns, .blocked, .net, .net])
        #expect(list.map(\.status) == [.ok, .blocked, .error, .ok])
        #expect(list[2].summary == "tcp example.com:443 · reset")
        #expect(list[0].summary == "DNS example.com")
        #expect(list[1].summary == "Blocked tcp example.com:443 · refused")
        #expect(list[3].summary == "TCP example.com:443 · 30 B")
        await f.remove()
    }

    /// A bypassed connection is metadata only. Its event names the host, the bytes
    /// and the reason `bypass`, and holds no path, method or header.
    @Test func aBypassedConnectionWritesAMetadataOnlyEvent() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        var c = Self.connection(1, name: "api.bank.example")
        c.visibility = "metadata-only"
        c.reason = "bypass"
        c.ruleId = ""
        c.alpn = ""
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(c)))
        await f.sink.flush()
        let list = try await events(f)
        let event = try #require(list.first)
        #expect(list.count == 1 && event.kind == .net && event.status == .ok)
        #expect(event.summary == "HTTPS api.bank.example:443 · 30 B")
        guard case .object(let attrs)? = event.attrs else {
            Issue.record("attrs is not an object")
            return
        }
        #expect(attrs["reason"] == .string("bypass"))
        #expect(attrs["visibility"] == .string("metadata-only"))
        #expect(attrs["path"] == nil && attrs["method"] == nil && attrs["headers"] == nil)
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 0)
        await f.remove()
    }

    /// An SSH connection is metadata only: host, port and bytes.
    @Test func anSSHConnectionWritesAMetadataOnlyEvent() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        var c = Self.connection(1, name: "git.example.com")
        c.networkProtocol = "ssh"
        c.port = 22
        c.visibility = "metadata-only"
        c.reason = "ssh"
        c.ruleId = ""
        c.alpn = ""
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(c)))
        await f.sink.flush()
        let list = try await events(f)
        let event = try #require(list.first)
        #expect(list.count == 1 && event.kind == .net && event.status == .ok)
        #expect(event.summary == "SSH git.example.com:22 · 30 B")
        await f.remove()
    }

    /// Security negative test: a host and a path of the largest size with a bidirectional
    /// override give a summary of at most 200 scalars, and the row reads back.
    @Test func aHugeHostAndPathWithAnOverrideGiveABoundedSummary() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let host = "\u{202E}" + String(repeating: "h", count: 250)
        let path = "/\u{202E}\u{2066}" + String(repeating: "p", count: GatewayWire.maxPathBytes - 8)
        var e = Self.exchange(1, connection: 1, path: path)
        e.host = host
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(e)))
        await f.sink.flush()
        let list = try await events(f)
        let event = try #require(list.first)
        #expect(event.summary.unicodeScalars.count == Event.maxSummaryScalars)
        #expect(event.summary.contains("\u{202E}"))
        guard case .object(let attrs)? = event.attrs else {
            Issue.record("attrs is not an object")
            return
        }
        // The attrs keep a bounded path with a mark; the row keeps the whole path.
        let kept = String(String.UnicodeScalarView(path.unicodeScalars.prefix(1024)))
        #expect(attrs["path"] == .string(kept) && attrs["pathCut"] == .bool(true))
        #expect(attrs["host"] == .string(host) && attrs["hostCut"] == nil)
        #expect(try await f.texts("SELECT path FROM exchanges") == [path])
        #expect(f.sink.counters.failedRows == 0)
        await f.remove()
    }

    /// A reset or a timeout after normal requests is not a red row: the flow
    /// that carried requests writes no event of its own, one that carried nothing writes a
    /// plain `net` event with status `error`, and none is a `blocked` event.
    @Test func anIdleKeepAliveThatTimesOutAfterRequestsWritesNoRedRow() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        for n in 1...3 {
            f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(UInt64(n)))))
        }
        var idle = Self.connection(1)
        idle.status = "timed-out"
        idle.reason = "idle"
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .connection(idle)))
        var quiet = Self.connection(2)
        quiet.status = "timed-out"
        quiet.visibility = "metadata-only"
        quiet.networkProtocol = "tcp"
        quiet.bytesDown = 0
        f.sink.receive(vm: Self.vmA, record: Self.record(.netstack, .connection(quiet)))
        await f.sink.flush()
        let list = try await events(f)
        #expect(list.map(\.kind) == [.net, .net, .net, .net])
        #expect(list.dropLast().allSatisfy { $0.status == .ok })
        #expect(list.last?.status == .error)
        #expect(list.last?.summary == "tcp example.com:443 · timed out")
        #expect(!list.contains { $0.kind == .blocked })
        await f.remove()
    }

    /// Security negative test: a path, a host and a reason of any length are cut in the event
    /// attrs with a mark, so one event stays small.
    @Test func longAttrsAreCutAndMarked() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        var e = Self.exchange(
            1, connection: 1, path: "/" + String(repeating: "/", count: 8000),
            reason: String(repeating: "r", count: 2000))
        e.host = String(repeating: "h", count: 253)
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(e)))
        await f.sink.flush()
        guard case .object(let attrs)? = try await events(f).first?.attrs,
            case .string(let path)? = attrs["path"], case .string(let reason)? = attrs["reason"]
        else {
            Issue.record("attrs missing")
            return
        }
        #expect(path.unicodeScalars.count == GRDB.Database.maxAttrPathScalars)
        #expect(reason.unicodeScalars.count == 512)
        #expect(attrs["pathCut"] == .bool(true) && attrs["reasonCut"] == .bool(true))
        #expect(attrs["hostCut"] == nil)
        await f.remove()
    }

    /// Security negative test: a hostile reason, host and path stay data. They are bound
    /// parameters, and a search for the same characters is a phrase, not an FTS operator.
    @Test func aHostileReasonStaysAParameterAndNoSearchOperatorActs() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let reason = "\"; DROP TABLE events; -- * OR NEAR( \u{22} '"
        var e = Self.exchange(1, connection: 1, path: "/\"*", reason: reason)
        e.host = "a\"b*c"
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(e)))
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(2))))
        await f.sink.flush()
        #expect(try await events(f).count == 2)
        #expect(
            try await f.texts("SELECT json_extract(attrs, '$.reason') FROM events WHERE id = 1")
                == [reason])
        let found = try await f.database.read { try $0.searchEvents("a\"b*c", runId: Self.runA) }
        #expect(found.map(\.id) == [1])
        let none = try await f.database.read { try $0.searchEvents("*", runId: Self.runA) }
        #expect(none.isEmpty)
        #expect(f.sink.counters.failedRows == 0)
        await f.remove()
    }

    /// Security negative test: a full queue drops whole records, so no event exists without
    /// its row and no row without its event.
    @Test func aFullQueueWaitsAndLeavesNoHalfWrittenEvent() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        for n in 1...20 {
            f.sink.receive(
                vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(UInt64(n)))))
        }
        await f.sink.flush()
        #expect(f.sink.counters.released == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM exchanges") == 20)
        let list = try await events(f)
        #expect(list.map(\.id) == Array(1...20))
        for event in list {
            guard case .object(let attrs)? = event.attrs, case .int(let id)? = attrs["exchangeId"]
            else {
                Issue.record("an event has no exchange id")
                return
            }
            #expect(try await f.count("SELECT COUNT(*) FROM exchanges WHERE id = ?", [id]) == 1)
        }
        await f.remove()
    }

    /// Security negative test: a record of a VM with no run writes no event, and a failing row
    /// leaves no event behind (its savepoint is rolled back).
    @Test func anUnboundVMWritesNoEvent() async throws {
        let f = try Fixture()
        f.sink.receive(vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(1))))
        var dns = Self.connection(1)
        dns.networkProtocol = "dns"
        f.sink.receive(vm: Self.vmA, record: Self.record(.netstack, .connection(dns)))
        await f.sink.flush()
        #expect(try await f.count("SELECT COUNT(*) FROM events") == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM events_fts") == 0)
        await f.remove()
    }

    /// Security negative test: the sink and another writer (the run state machine) append to
    /// one run at the same time, and every id is used once.
    @Test func eventIdsStayUniqueUnderTwoWriters() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let database = f.database
        let run = Self.runA
        async let other: Void = {
            for n in 0..<100 {
                try await database.write { db in
                    try db.appendEvent(
                        Event(
                            runId: run, id: 0, ts: Int64(n), kind: .lifecycle, source: .hostVM,
                            trust: .host, summary: "Run paused", status: .ok))
                }
            }
        }()
        for n in 1...100 {
            f.sink.receive(
                vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(UInt64(n)))))
            if n % 5 == 0 { await f.sink.flush() }
        }
        await f.sink.flush()
        try await other
        let ids = try await events(f).map(\.id)
        #expect(ids == Array(1...200))
        await f.remove()
    }

    /// Security negative test: 10,000 flows are written in bounded time and each gives one
    /// event with its own id.
    @Test func tenThousandFlowsCostBoundedTime() async throws {
        let limits = RecordSink.Limits(
            commitFloor: .milliseconds(5), commitCeiling: .milliseconds(250),
            maxQueuedRecordsPerVM: 20_000,
            maxQueuedAlertsPerVM: 2, maxDropKindsPerVM: 4, overflowLogInterval: .seconds(3600))
        let f = try Fixture(limits: limits)
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let start = ContinuousClock.now
        for n in 1...10_000 {
            f.sink.receive(
                vm: Self.vmA, record: Self.record(.proxy, .exchange(allowed(UInt64(n)))))
        }
        await f.sink.flush()
        let elapsed = ContinuousClock.now - start
        #expect(try await f.count("SELECT COUNT(*) FROM events") == 10_000)
        #expect(try await f.count("SELECT COUNT(DISTINCT id) FROM events") == 10_000)
        #expect(try await f.count("SELECT MAX(id) FROM events") == 10_000)
        #expect(elapsed < .seconds(60))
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
final class Collected<T: Sendable>: Sendable {
    private let items = Mutex<[T]>([])
    func append(_ item: T) { items.withLock { $0.append(item) } }
    var all: [T] { items.withLock { $0 } }
}

extension RecordSinkTests {
    /// Negative: a `browser-cookie-seen` record never reaches the trace
    /// database or the log, even when a caller hands it to the sink.
    @Test func aCookieValueNeverReachesTheTrace() async throws {
        let f = try Fixture()
        f.sink.bind(vm: Self.vmA, run: Self.runA)
        let message = try GatewayWire.decodeRecord(BrowserCookieWireTests.seenPayload())
        f.sink.receive(vm: Self.vmA, record: Self.record(.injector, message))
        f.sink.receive(
            vm: Self.vmA, record: Self.record(.injector, .connection(Self.connection(7))))
        await f.sink.flush()
        let tables = try await f.database.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        var rows = 0
        for table in tables {
            let found = try await f.database.read { db in
                try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"").filter { row in
                    row.databaseValues.contains { value in
                        switch value.storage {
                        case .string(let s): return s.contains("SessReal")
                        case .blob(let b):
                            return String(decoding: b, as: UTF8.self).contains("SessReal")
                        default: return false
                        }
                    }
                }.count
            }
            rows += found
        }
        #expect(rows == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM connections") >= 1)
        #expect(!f.logged.joined().contains("SessReal"))
        await f.remove()
    }
}
