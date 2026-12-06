import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

// The host rows of `networkHosts` and the `host` filter of `allEventsPage` (amendment C67).
// Every database is in a temporary home, never the real data folder.

@Suite struct NetworkHostQueryTests {
    private let runA = RunID(ulid: ULID(value: 1))
    private let runB = RunID(ulid: ULID(value: 2))

    private func request(
        _ host: String, connection: Int64? = nil, up: Int64 = 0, down: Int64 = 0,
        address: String? = nil
    ) -> [String: RecordJSON] {
        var members: [String: RecordJSON] = [
            "protocol": .string("http"), "host": .string(host),
            "bytesUp": .int(up), "bytesDown": .int(down),
        ]
        if let connection { members["connectionId"] = .int(connection) }
        if let address { members["address"] = .string(address) }
        return members
    }

    private func page(_ f: NetworkFixture, _ request: NetworkHostsRequest) async throws
        -> NetworkHostsPage
    {
        try await f.database.read { try $0.networkHostsPage(request) }
    }

    @Test func anEmptyTableGivesAnEmptyPage() async throws {
        let f = try NetworkFixture()
        let page = try await page(f, NetworkHostsRequest())
        #expect(page.rows.isEmpty && page.nextCursor == nil)
        #expect(page.unplacedBlocked == 0 && page.windowStart == nil)
        await f.remove()
    }

    @Test func twoRunsOfOneHostAddUp() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addRun(runB, agent: "codex")
        try await f.addConnection(runA, 1, address: "160.79.104.10")
        try await f.addConnection(runB, 1, address: "160.79.104.11")
        try await f.addNet(
            runA, ts: 100, request("api.anthropic.com", connection: 1, up: 10, down: 20))
        try await f.addNet(
            runB, ts: 200, request("api.anthropic.com", connection: 1, up: 1, down: 2))
        try await f.addNet(
            runB, ts: 150, kind: .blocked, request("api.anthropic.com", connection: 9))
        // Not a request: other kinds are left out.
        try await f.addNet(runA, ts: 120, kind: .dns, request("api.anthropic.com"))
        let page = try await page(f, NetworkHostsRequest())
        let row = try #require(page.rows.first)
        #expect(page.rows.count == 1)
        #expect(row.host == "api.anthropic.com" && row.runs == 2 && row.requests == 3)
        #expect(row.blocked == 1 && row.bytesUp == 11 && row.bytesDown == 22)
        #expect(row.firstTs == 100 && row.lastTs == 200)
        #expect(row.addresses == ["160.79.104.10", "160.79.104.11"])
        #expect(row.buckets.reduce(0, +) == 3)
        // The blocked request on connection 9 has no connection row: it has no place.
        #expect(page.unplacedBlocked == 1)
        // The agent filter narrows the rows.
        let codex = try await self.page(f, NetworkHostsRequest(agentId: "codex"))
        #expect(codex.rows.first?.runs == 1 && codex.rows.first?.requests == 2)
        await f.remove()
    }

    @Test func bucketEdgesFallInTheFirstAndLastBucket() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        // The window is 0 to 2399: 24 buckets of 100.
        try await f.addNet(runA, ts: 0, request("a.test"))
        try await f.addNet(runA, ts: 99, request("a.test"))
        try await f.addNet(runA, ts: 100, request("a.test"))
        try await f.addNet(runA, ts: 2399, request("a.test"))
        let page = try await page(f, NetworkHostsRequest())
        let buckets = try #require(page.rows.first?.buckets)
        #expect(buckets.count == 24)
        #expect(buckets[0] == 2 && buckets[1] == 1 && buckets[23] == 1)
        #expect(buckets.reduce(0, +) == 4)
        #expect(page.windowStart == 0 && page.windowEnd == 2399)
        // A request window: events outside it do not count.
        let narrow = try await self.page(f, NetworkHostsRequest(from: 0, to: 99))
        #expect(narrow.rows.first?.requests == 2 && narrow.rows.first?.buckets.reduce(0, +) == 2)
        await f.remove()
    }

    @Test func privateAddressesAndHostsWithoutAddressAreLeftOut() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addConnection(runA, 1, address: "10.0.0.5")
        try await f.addConnection(runA, 2, address: "198.18.0.7")
        try await f.addConnection(runA, 3, address: "93.184.216.34")
        try await f.addNet(runA, ts: 10, request("a.test", connection: 1))
        try await f.addNet(runA, ts: 11, request("a.test", connection: 2))
        try await f.addNet(runA, ts: 12, request("a.test", connection: 3))
        try await f.addNet(runA, ts: 13, request("a.test", address: "192.168.1.1"))
        try await f.addNet(runA, ts: 14, request("noplace.test"))
        let page = try await page(f, NetworkHostsRequest())
        #expect(page.rows.map(\.host) == ["noplace.test", "a.test"])
        #expect(page.rows.map(\.addresses) == [[], ["93.184.216.34"]])
        await f.remove()
    }

    /// The real shape of a run: every exchange names av-proxy's connection, dialled at the
    /// gateway's DNS pool; the servers' addresses are on av-injector's connections of the same
    /// run and name. The host rows get the servers' addresses, as the run's own map does.
    @Test func hostsGetTheServerAddressesOfTheirName() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addRun(runB)
        try await f.addConnection(runA, 5, address: "198.18.0.3", name: "api.anthropic.com")
        try await f.addConnection(runA, 6, address: "160.79.104.10", name: "api.anthropic.com")
        try await f.addConnection(runA, 9, address: "198.18.0.4", name: "github.com")
        try await f.addConnection(runA, 10, address: "140.82.112.3", name: "github.com")
        try await f.addConnection(
            runA, 13, address: "91.189.91.157", name: "ntp.ubuntu.com", proto: "dns")
        // Another run's connection of the same name does not count.
        try await f.addConnection(runB, 10, address: "140.82.112.4", name: "github.com")
        try await f.addNet(runA, ts: 10, request("api.anthropic.com", connection: 5))
        try await f.addNet(runA, ts: 20, request("github.com", connection: 9))
        try await f.addNet(runA, ts: 30, request("ntp.ubuntu.com"))
        let page = try await page(f, NetworkHostsRequest())
        #expect(page.rows.map(\.host) == ["ntp.ubuntu.com", "github.com", "api.anthropic.com"])
        #expect(page.rows.map(\.addresses) == [[], ["140.82.112.3"], ["160.79.104.10"]])
        await f.remove()
    }

    @Test func pagingReturnsEachRowOnceNewestFirst() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        for n in 0..<25 {
            try await f.addNet(runA, ts: Int64(1000 + n * 10), request("h\(n).test"))
        }
        // Two hosts with the same last time: the host decides the order.
        try await f.addNet(runA, ts: 1240, request("z.test"))
        var seen: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            let page = try await page(f, NetworkHostsRequest(limit: 7, cursor: cursor))
            #expect(page.rows.count <= 7)
            if pages > 0 { #expect(page.unplacedBlocked == nil) }
            seen += page.rows.map(\.host)
            cursor = page.nextCursor
            pages += 1
        } while cursor != nil && pages < 10
        #expect(pages == 4)
        #expect(seen.count == 26 && Set(seen).count == 26)
        #expect(Array(seen.prefix(3)) == ["z.test", "h24.test", "h23.test"])
        // A new request after the first page does not move a row: the window is fixed.
        let first = try await page(f, NetworkHostsRequest(limit: 20))
        try await f.addNet(runA, ts: 5000, request("h0.test"))
        let second = try await page(f, NetworkHostsRequest(limit: 20, cursor: first.nextCursor))
        #expect(Set(first.rows.map(\.host)).isDisjoint(with: second.rows.map(\.host)))
        #expect(first.rows.count + second.rows.count == 26)
        await f.remove()
    }

    @Test func aCursorOfOtherFiltersOrBadFormIsRefused() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addNet(runA, ts: 1, request("a.test"))
        try await f.addNet(runA, ts: 2, request("b.test"))
        let first = try await page(f, NetworkHostsRequest(limit: 1))
        let cursor = try #require(first.nextCursor)
        for bad in [
            NetworkHostsRequest(agentId: "other", limit: 1, cursor: cursor),
            NetworkHostsRequest(cursor: "h1.1.2.1.0000000000000000.61"),
            NetworkHostsRequest(cursor: "h1.x.1.2.0000000000000000.61"),
            NetworkHostsRequest(cursor: "h1.1.1.2.0000000000000000.6"),
            NetworkHostsRequest(cursor: "c1.1.1.0000000000000000.run"),
        ] {
            await #expect(throws: AviaryError.self) {
                try await f.database.read { try $0.networkHostsPage(bad) }
            }
        }
        await f.remove()
    }

    @Test func theHostFilterOfAllEventsPage() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addRun(runB)
        try await f.addNet(runA, ts: 1, request("a.test"))
        try await f.addNet(runB, ts: 2, request("a.test"))
        try await f.addNet(runA, ts: 3, request("b.test"))
        try await f.addNet(runA, ts: 4, request("a.test.evil"))
        let all = try await f.database.read {
            try $0.allEventsPage(AllEventsRequest(networkOnly: true, limit: 1, host: "a.test"))
        }
        #expect(all.items.map(\.event.ts) == [2])
        let cursor = try #require(all.nextCursor)
        let rest = try await f.database.read {
            try $0.allEventsPage(
                AllEventsRequest(networkOnly: true, limit: 1, cursor: cursor, host: "a.test"))
        }
        #expect(rest.items.map(\.event.ts) == [1] && rest.nextCursor == nil)
        // A cursor of another host is refused.
        await #expect(throws: AviaryError.self) {
            try await f.database.read {
                try $0.allEventsPage(
                    AllEventsRequest(networkOnly: true, limit: 1, cursor: cursor, host: "b.test"))
            }
        }
        await f.remove()
    }

    /// Migration 9: the network kinds of a time range are read through `events_kind_ts`, not by
    /// a scan of every event.
    @Test func theNetworkRangeUsesTheKindIndex() async throws {
        let f = try NetworkFixture()
        let plan = try await f.database.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    EXPLAIN QUERY PLAN SELECT COUNT(*) FROM events e JOIN runs r ON r.id = e.runId
                    WHERE e.kind IN ('net', 'blocked') AND e.ts >= ? AND e.ts <= ?
                    """, arguments: [1, 2]
            ).map { ($0["detail"] as String?) ?? "" }
        }
        #expect(plan.contains { $0.contains("events_kind_ts") })
        #expect(!plan.contains { $0 == "SCAN e" })
        await f.remove()
    }
}
