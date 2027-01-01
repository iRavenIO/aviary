import AviaryKit
import AviaryTestSupport
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

// The event writer and the event queries. Every database is in a
// temporary home, never the real data folder.

@Suite struct EventQueryTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase

        init() throws {
            home = try makeTemporaryHome()
            database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func addRun(_ run: RunID, state: RunState = .running) async throws {
            let row = Run(
                id: run, projectId: "p-abc123", agentId: "claude-code", state: state,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        ON CONFLICT (id) DO NOTHING
                        """)
                try db.insertRun(row)
            }
        }

        /// Appends `count` events of `kind` to `run` and returns the stored ids.
        @discardableResult
        func append(
            _ run: RunID, _ count: Int, kind: EventKind = .net, summary: String = "GET a/b"
        ) async throws -> [Int] {
            try await database.write { db in
                try (0..<count).map { n in
                    try db.appendEvent(
                        Event(
                            runId: run, id: 0, ts: Int64(n), kind: kind, source: .hostGateway,
                            trust: .host, summary: summary, status: .ok)
                    ).id
                }
            }
        }
    }

    private let runA = RunID(ulid: ULID(value: 1))
    private let runB = RunID(ulid: ULID(value: 2))

    private func page(_ f: Fixture, _ request: EventsRequest, run: RunID) async throws
        -> EventsPage?
    {
        try await f.database.read { try $0.eventsPage(request, run: run) }
    }

    /// The filter comes before the cut, so many other notes cannot hide the history.
    @Test func ruleHistoryIsFilteredBeforeItIsCut() async throws {
        let f = try Fixture()
        try await f.database.write { db in
            func note(_ text: String, _ id: String) throws {
                try db.appendEvent(
                    Event(
                        runId: runA, id: 0, ts: 1, kind: .system, source: .hostVM, trust: .host,
                        summary: text, status: .ok,
                        attrs: .object([
                            "note": .string(text), "ruleId": .string(id),
                            "host": .string("h.example"),
                        ])))
            }
            for _ in 0..<4100 { try note("other", "x") }
            try note("rule-added", "a")
            try note("rule-removed", "a")
            try note("rule-added", "b")
        }
        let changes = try await f.database.read { try $0.ruleChanges(run: runA) }
        #expect(changes.map(\.ruleId) == ["a", "a", "b"])
        #expect(changes.map(\.added) == [true, false, true])
        // Another run's notes are not mixed in.
        #expect(try await f.database.read { try $0.ruleChanges(run: runB) }.isEmpty)
        await f.remove()
    }

    @Test func idsRiseFromOneForEachRunAndTheGivenIdIsIgnored() async throws {
        let f = try Fixture()
        #expect(try await f.append(runA, 3) == [1, 2, 3])
        #expect(try await f.append(runB, 2) == [1, 2])
        let id = try await f.database.write { db in
            try db.appendEvent(
                Event(
                    runId: runA, id: 99, ts: 1, kind: .lifecycle, source: .hostVM, trust: .host,
                    summary: "Run started", status: .ok)
            ).id
        }
        #expect(id == 4)
        await f.remove()
    }

    @Test func aTooLongSummaryIsCutToTheTableLimit() async throws {
        let f = try Fixture()
        try await f.append(runA, 1, summary: String(repeating: "x", count: 900))
        let stored = try await f.database.read { try Event.fetchAll($0) }
        #expect(stored.first?.summary.unicodeScalars.count == Event.maxSummaryScalars)
        await f.remove()
    }

    @Test func afterIdAndLimitGivePagesWithHasMoreAndLastId() async throws {
        let f = try Fixture()
        try await f.addRun(runA, state: .running)
        try await f.append(runA, 25)
        let first = try #require(
            try await page(f, EventsRequest(runId: runA.rawValue, afterId: 0, limit: 10), run: runA)
        )
        #expect(first.events.map(\.id) == Array(1...10))
        #expect(first.hasMore && first.lastId == 10 && first.state == .running)
        let second = try #require(
            try await page(
                f, EventsRequest(runId: runA.rawValue, afterId: 10, limit: 10), run: runA))
        #expect(second.events.map(\.id) == Array(11...20) && second.hasMore)
        let last = try #require(
            try await page(
                f, EventsRequest(runId: runA.rawValue, afterId: 20, limit: 10), run: runA))
        #expect(last.events.map(\.id) == Array(21...25) && !last.hasMore && last.lastId == 25)
        let empty = try #require(
            try await page(
                f, EventsRequest(runId: runA.rawValue, afterId: 25, limit: 10), run: runA))
        #expect(empty.events.isEmpty && !empty.hasMore && empty.lastId == 25)
        await f.remove()
    }

    @Test func tailGivesTheNewestNInAscendingOrder() async throws {
        let f = try Fixture()
        try await f.addRun(runA, state: .completed)
        try await f.append(runA, 30)
        let request = EventsRequest(runId: runA.rawValue, afterId: 5, limit: 10, tail: 7)
        let reply = try #require(try await page(f, request, run: runA))
        #expect(reply.events.map(\.id) == Array(24...30))
        #expect(reply.lastId == 30 && !reply.hasMore && reply.state == .completed)
        await f.remove()
    }

    @Test func kindsFilterAndAnEmptyListMatchesNothing() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        try await f.append(runA, 2, kind: .net)
        try await f.append(runA, 1, kind: .dns)
        try await f.append(runA, 1, kind: .lifecycle)
        let some = try #require(
            try await page(
                f, EventsRequest(runId: runA.rawValue, kinds: [.net, .dns, .net]), run: runA))
        #expect(some.events.map(\.kind) == [.net, .net, .dns])
        let none = try #require(
            try await page(f, EventsRequest(runId: runA.rawValue, kinds: []), run: runA))
        #expect(none.events.isEmpty)
        let tail = try #require(
            try await page(
                f, EventsRequest(runId: runA.rawValue, kinds: [.dns, .lifecycle], tail: 5),
                run: runA))
        #expect(tail.events.map(\.id) == [3, 4])
        await f.remove()
    }

    /// Security negative test: `refreshIds` gives the rows of this run only, and never more
    /// than the cap, whatever the caller sends.
    @Test func refreshedRowsBelongToTheRunAndAreCapped() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        try await f.addRun(runB)
        try await f.append(runA, 3)
        try await f.append(runB, 5)
        var request = EventsRequest(runId: runA.rawValue, afterId: 3, refreshIds: [2, 5, 4, 999])
        let reply = try #require(try await page(f, request, run: runA))
        #expect(reply.events.isEmpty)
        #expect(reply.refreshed.map(\.id) == [2])
        #expect(reply.refreshed.allSatisfy { $0.runId == runA })
        // Past the cap the query takes the lowest ids and ignores duplicates and negatives.
        try await f.append(runA, 400)
        request.refreshIds = Array(1...400) + [-1, 1]
        let big = try #require(try await page(f, request, run: runA))
        #expect(big.refreshed.count == EventsRequest.maxRefreshIds)
        await f.remove()
    }

    /// Security negative test: a request that skipped the checks still cannot get a reply
    /// larger than the caps.
    @Test func theQueriesApplyTheCapsAgain() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        try await f.append(runA, 2100)
        let wide = EventsRequest(runId: runA.rawValue, afterId: -50, limit: 1_000_000)
        let reply = try #require(try await page(f, wide, run: runA))
        #expect(reply.events.count == EventsRequest.maxLimit && reply.hasMore)
        var tail = wide
        tail.tail = 1_000_000
        let newest = try #require(try await page(f, tail, run: runA))
        #expect(newest.events.count == EventsRequest.maxTail && newest.lastId == 2100)
        var none = wide
        none.limit = -3
        let one = try #require(try await page(f, none, run: runA))
        #expect(one.events.count == 1)
        await f.remove()
    }

    /// Security negative test: a page stops at the byte cap and says more waits; the next
    /// request continues from `lastId`, and one event larger than the cap still comes.
    @Test func aPageStopsAtTheByteCapAndAlwaysHoldsOneEvent() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        let big = String(repeating: "p", count: 400_000)
        try await f.database.write { db in
            for n in 0..<30 {
                try db.appendEvent(
                    Event(
                        runId: runA, id: 0, ts: Int64(n), kind: .net, source: .hostGateway,
                        trust: .host, summary: "GET a/b", status: .ok,
                        attrs: .object(["path": .string(big)])))
            }
        }
        var seen: [Int] = []
        var after = 0
        for _ in 0..<10 {
            let reply = try #require(
                try await page(f, EventsRequest(runId: runA.rawValue, afterId: after), run: runA))
            let bytes = reply.events.reduce(0) { $0 + Database.eventBytes($1) }
            #expect(!reply.events.isEmpty)
            #expect(bytes <= Database.maxPageBytes)
            seen += reply.events.map(\.id)
            after = reply.lastId
            if !reply.hasMore { break }
            #expect(reply.events.count < 30)
        }
        #expect(seen == Array(1...30))
        let tail = try #require(
            try await page(f, EventsRequest(runId: runA.rawValue, tail: 2000), run: runA))
        #expect(tail.events.last?.id == 30 && tail.events.count < 30)
        // One event over the cap on its own is still returned.
        try await f.database.write { db in
            try db.appendEvent(
                Event(
                    runId: runB, id: 0, ts: 1, kind: .net, source: .hostGateway, trust: .host,
                    summary: "x", status: .ok,
                    attrs: .object(["path": .string(String(repeating: "q", count: 5 << 20))])))
        }
        try await f.addRun(runB)
        let single = try #require(try await page(f, EventsRequest(runId: runB.rawValue), run: runB))
        #expect(single.events.count == 1)
        await f.remove()
    }

    @Test func aMissingRunHasNoPage() async throws {
        let f = try Fixture()
        try await f.append(runA, 2)
        #expect(try await page(f, EventsRequest(runId: runA.rawValue), run: runA) == nil)
        await f.remove()
    }

    /// Security negative test: text with quotes, stars and SQL stays data in the summary and
    /// the search text; every table is still there afterwards and the page reads it back.
    @Test func hostileTextStaysData() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        let text = "x'); DROP TABLE events; -- \" * NEAR( \u{202E}"
        try await f.append(runA, 1, summary: text)
        let reply = try #require(try await page(f, EventsRequest(runId: runA.rawValue), run: runA))
        #expect(reply.events.first?.summary == text)
        let found = try await f.database.read { try $0.searchEvents("NEAR(", runId: runA) }
        #expect(found.count == 1)
        let tables = try await f.database.read {
            try Int.fetchOne(
                $0, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('events', 'runs')")
        }
        #expect(tables == 2)
        await f.remove()
    }

    /// Security negative test: two writers on one run, many tasks at once, use each id once.
    @Test func concurrentWritersNeverShareAnId() async throws {
        let f = try Fixture()
        let database = f.database
        let run = runA
        try await withThrowingTaskGroup(of: Void.self) { group in
            for writer in 0..<4 {
                group.addTask {
                    for n in 0..<50 {
                        try await database.write { db in
                            try db.appendEvent(
                                Event(
                                    runId: run, id: 0, ts: Int64(n), kind: .net,
                                    source: writer % 2 == 0 ? .hostGateway : .hostVM,
                                    trust: .host, summary: "w\(writer)", status: .ok))
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        let ids = try await database.read {
            try Int.fetchAll(
                $0, sql: "SELECT id FROM events WHERE runId = ? ORDER BY id",
                arguments: [run.rawValue])
        }
        #expect(ids == Array(1...200))
        await f.remove()
    }

    /// Security negative test: 10,000 events in one run append and read in bounded time.
    @Test func tenThousandEventsCostBoundedTime() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        let start = ContinuousClock.now
        try await f.append(runA, 10_000)
        let reply = try #require(
            try await page(f, EventsRequest(runId: runA.rawValue, tail: 2000), run: runA))
        #expect(reply.events.count == 2000 && reply.lastId == 10_000)
        #expect(!checksTime || ContinuousClock.now - start < .seconds(60))
        await f.remove()
    }

    @Test func coverageCountsConnectionsRequestsAndIPv6Drops() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        try await f.database.write { db in
            func connection(_ id: Int, _ visibility: String, _ status: String) throws {
                try db.execute(
                    sql: """
                        INSERT INTO connections (runId, id, startTs, protocol, visibility, status)
                        VALUES (?, ?, 1, 'tcp', ?, ?)
                        """,
                    arguments: [runA.rawValue, id, visibility, status])
            }
            try connection(1, "inspected", "completed")
            try connection(2, "inspected", "reset")
            try connection(3, "metadata-only", "completed")
            try connection(4, "blocked", "refused")
            try db.execute(
                sql: """
                    INSERT INTO exchanges (runId, id, connectionId, ts, method, host, path, blocked)
                    VALUES (?, 1, 1, 1, 'GET', 'h', '/', 1), (?, 2, 1, 1, 'GET', 'h', '/', 0)
                    """,
                arguments: [runA.rawValue, runA.rawValue])
            try db.execute(
                sql: """
                    INSERT INTO drop_counters (runId, kind, packets) VALUES (?, 'ipv6', 7), (?, 'udp', 9)
                    """,
                arguments: [runA.rawValue, runA.rawValue])
        }
        let coverage = try await f.database.read { try $0.networkCoverage(run: runA) }
        #expect(
            coverage
                == NetworkCoverage(
                    connections: 4, inspected: 2, metadataOnly: 1, blocked: 2,
                    droppedIPv6Packets: 7, destinations: []))
        let other = try await f.database.read { try $0.networkCoverage(run: runB) }
        #expect(other == NetworkCoverage(destinations: []))
        await f.remove()
    }

    private func addConnection(
        _ db: GRDB.Database, _ run: RunID, _ id: Int, address: String?, name: String? = nil,
        proto: String = "https", visibility: String = "inspected", status: String = "completed",
        up: Int = 0, down: Int = 0
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO connections (runId, id, startTs, protocol, visibility, name, address,
                    status, bytesUp, bytesDown)
                VALUES (?, ?, 1, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [run.rawValue, id, proto, visibility, name, address, status, up, down])
    }

    @Test func destinationsAreGroupedByAddressAndNameAndCountBytesAndBlocked() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        try await f.database.write { db in
            try addConnection(
                db, runA, 1, address: "93.184.216.34", name: "example.com", up: 10, down: 90)
            try addConnection(
                db, runA, 2, address: "93.184.216.34", name: "example.com", up: 5, down: 5)
            try addConnection(
                db, runA, 3, address: "93.184.216.34", name: "example.com", visibility: "blocked",
                status: "refused")
            // The same address under another name is another group; no name is a group too.
            try addConnection(
                db, runA, 4, address: "93.184.216.34", name: "www.example.com", down: 1)
            try addConnection(db, runA, 5, address: "2606:4700::1111", down: 500)
            // Another run's rows are not counted.
            try addConnection(
                db, runB, 1, address: "93.184.216.34", name: "example.com", down: 9999)
        }
        let list = try #require(
            try await f.database.read { try $0.networkCoverage(run: runA) }.destinations)
        #expect(
            list == [
                NetworkDestination(
                    address: "2606:4700::1111", name: nil, connections: 1, bytes: 500, blocked: 0),
                NetworkDestination(
                    address: "93.184.216.34", name: "example.com", connections: 3, bytes: 110,
                    blocked: 1),
                NetworkDestination(
                    address: "93.184.216.34", name: "www.example.com", connections: 1, bytes: 1,
                    blocked: 0),
            ])
        await f.remove()
    }

    @Test func destinationsLeaveOutDNSPoolPrivateAndUnparsableAddresses() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        let hidden = [
            "198.18.0.5", "198.19.255.255", "10.0.0.1", "172.16.0.1", "172.31.255.255",
            "192.168.1.1", "127.0.0.1", "169.254.169.254", "0.0.0.0", "::", "::1", "fe80::1",
            "febf::1", "fc00::1", "fd12:3456::1", "::ffff:10.0.0.1", "::ffff:198.18.0.1",
            "::ffff:127.0.0.1", "fe80::1%en0", "not an address", "93.184.216.34:443", "1.2.3",
            "010.0.0.1x", "2001:db8::zz",
        ]
        let shown = [
            "198.17.255.255", "198.20.0.1", "172.15.0.1", "172.32.0.1", "11.0.0.1",
            "169.253.0.1", "2606:4700::1", "::ffff:8.8.8.8", "fec0::1", "fe00::1",
        ]
        try await f.database.write { db in
            var id = 1
            for address in hidden + shown {
                try addConnection(db, runA, id, address: address, down: 1)
                id += 1
            }
            try addConnection(db, runA, id, address: nil, down: 1)
            try addConnection(db, runA, id + 1, address: "", down: 1)
            try addConnection(db, runA, id + 2, address: "8.8.4.4", proto: "dns", down: 1)
        }
        let list = try #require(
            try await f.database.read { try $0.networkCoverage(run: runA) }.destinations)
        #expect(Set(list.map(\.address)) == Set(shown))
        await f.remove()
    }

    @Test func destinationsAreCappedAtFiveHundredLargestFirst() async throws {
        let f = try Fixture()
        try await f.addRun(runA)
        try await f.database.write { db in
            for index in 0..<650 {
                try addConnection(
                    db, runA, index + 1, address: "\(20 + index / 250).\(index % 250).1.1",
                    down: 1000 - index)
            }
        }
        let list = try #require(
            try await f.database.read { try $0.networkCoverage(run: runA) }.destinations)
        #expect(list.count == NetworkDestination.maxCount)
        #expect(list.map(\.bytes) == list.map(\.bytes).sorted(by: >))
        #expect(list.first?.bytes == 1000 && list.last?.bytes == 501)
        await f.remove()
    }
}
