import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon that answers `allEvents` with the pages the test gives it, in order.
private final class FakeNetworkClient: AllEventsClient, @unchecked Sendable {
    private let lock = NSLock()
    private var pages: [AllEventsPage] = []
    private var seen: [AllEventsRequest] = []

    func queue(_ page: AllEventsPage) { lock.withLock { pages.append(page) } }
    var requests: [AllEventsRequest] { lock.withLock { seen } }

    func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage {
        lock.withLock {
            seen.append(request)
            return pages.isEmpty ? AllEventsPage(items: [], nextCursor: nil) : pages.removeFirst()
        }
    }
}

@MainActor
struct AllNetworkModelTests {
    nonisolated static let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-03 10:15:30 UTC.
    nonisolated static let nowDate = Date(timeIntervalSince1970: 1_796_292_930)
    nonisolated static let nowMicros: EpochMicroseconds = 1_796_292_930_000_000
    nonisolated static let r1 = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!
    nonisolated static let r2 = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W5")!

    /// 8.0.0.0 to 8.255.255.255 is US; 20.0.0.0 and up is DE; the rest has no country.
    static var geo: GeoData {
        func i16(_ v: Double) -> [UInt8] {
            let n = Int16(v * 100)
            return [UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)]
        }
        var out = Array("AVGM".utf8) + [1, 0, 2]
        for (code, name, lon, lat) in [
            ("US", "United States", -98.0, 39.0), ("DE", "Germany", 10.0, 51.0),
        ] {
            out +=
                Array(code.utf8) + [UInt8(name.utf8.count)] + Array(name.utf8) + i16(lon) + i16(lat)
        }
        out += [0, 0, 0, 0]
        return GeoData(table: GeoTable(data: TinyGeo.standard)!, map: GeoMap(data: Data(out))!)
    }

    nonisolated static func item(
        _ id: Int, host: String, address: String? = "8.8.8.8", kind: EventKind = .net,
        status: EventStatus = .ok, run: RunID = r1, agent: String = "claude-code",
        project: String = "web", secondsAgo: Int = 0
    ) -> AllEventsItem {
        var attrs: [String: RecordJSON] = ["host": .string(host)]
        if let address { attrs["address"] = .string(address) }
        let event = Event(
            runId: run, id: id, ts: nowMicros - EpochMicroseconds(secondsAgo) * 1_000_000,
            kind: kind, source: .hostGateway, trust: .host, summary: "s", status: status,
            attrs: .object(attrs))
        return AllEventsItem(event: event, agentId: agent, projectId: project)
    }

    nonisolated static var sample: [AllEventsItem] {
        [
            item(5, host: "api.openai.com", run: r2, agent: "codex", secondsAgo: 10),
            item(4, host: "API.openai.com", secondsAgo: 20),
            item(3, host: "tracker.test", address: "20.0.0.1", kind: .blocked, secondsAgo: 30),
            item(2, host: "api.openai.com", status: .blocked, secondsAgo: 40),
            item(1, host: "api.openai.com", kind: .dns, secondsAgo: 50),
            item(6, host: "old.test", address: nil, secondsAgo: 90_000),
        ]
    }

    private func model(_ client: FakeNetworkClient, geo: GeoData? = nil) -> AllNetworkModel {
        AllNetworkModel(client: client, geo: geo, now: { Self.nowDate }, timeZone: Self.utc)
    }

    private func loaded(geo: GeoData? = nil) async -> AllNetworkModel {
        let client = FakeNetworkClient()
        client.queue(AllEventsPage(items: Self.sample, nextCursor: nil))
        let network = model(client, geo: geo)
        await network.refresh()
        return network
    }

    @Test func asksForNetworkEventsOfAllKinds() async {
        let client = FakeNetworkClient()
        await model(client).refresh()
        #expect(client.requests.count == 1)
        #expect(client.requests.first?.networkOnly == true)
        #expect(client.requests.first?.kinds == nil)
    }

    @Test func groupsByHostIgnoringCase() async {
        let network = await loaded()
        #expect(network.hosts.map(\.id) == ["api.openai.com", "tracker.test", "old.test"])
        let api = network.hosts[0]
        // The `dns` lookup is not a request.
        #expect(api.requests == 3)
        #expect(api.requestsText == "3 requests")
        #expect(api.lastMicros == Self.nowMicros - 10_000_000)
        #expect(api.lastText == "10:15:20")
        #expect(network.hosts[2].lastText == "2 Dec 09:15:30")
    }

    @Test func countsBlockedByKindAndStatus() async {
        let network = await loaded()
        let byId = Dictionary(uniqueKeysWithValues: network.hosts.map { ($0.id, $0) })
        #expect(byId["api.openai.com"]?.blocked == 1)
        #expect(byId["api.openai.com"]?.allowed == 2)
        #expect(byId["api.openai.com"]?.blockedText == "1 blocked")
        #expect(byId["tracker.test"]?.blocked == 1)
        #expect(byId["old.test"]?.blocked == 0)
        #expect(byId["old.test"]?.blockedText == nil)
    }

    @Test func hostSeenFromTwoAgentsListsBoth() async {
        let network = await loaded()
        #expect(network.hosts[0].agentIds == ["claude-code", "codex"])
        #expect(network.hosts[1].agentIds == ["claude-code"])
    }

    @Test func chipFiltersAllowedAndBlocked() async {
        let network = await loaded()
        network.hostFilter = .blocked
        #expect(network.hosts.map(\.id) == ["api.openai.com", "tracker.test"])
        network.hostFilter = .allowed
        #expect(network.hosts.map(\.id) == ["api.openai.com", "old.test"])
        network.hostFilter = .all
        #expect(network.hosts.count == 3)
        #expect(network.allHosts.count == 3)
    }

    @Test func agentProjectAndTimeFiltersGoToTheDaemon() async {
        let client = FakeNetworkClient()
        let network = model(client)
        await network.setAgent("codex")
        await network.setProject("api")
        await network.setTimeRange(.lastHour)
        let last = client.requests.last
        #expect(client.requests.count == 3)
        #expect(last?.agentId == "codex" && last?.projectId == "api")
        #expect(last?.from == Self.nowMicros - 3_600_000_000)
        #expect(network.agentFilter == "codex" && network.timeRange == .lastHour)
    }

    @Test func mapPlacesAndPlaceFilter() async {
        let network = await loaded(geo: Self.geo)
        #expect(network.hasMap)
        #expect(Set(network.map.dots.map(\.code)) == ["US", "DE"])
        // Four connections had a public address; the one with none is not placed.
        #expect(network.map.total == 5 && network.map.unlocated == 1)
        network.placeFilter = "DE"
        #expect(network.hosts.map(\.id) == ["tracker.test"])
        network.placeFilter = "US"
        #expect(network.hosts.map(\.id) == ["api.openai.com"])
        network.hostFilter = .blocked
        #expect(network.hosts.map(\.id) == ["api.openai.com"])
        network.placeFilter = nil
        #expect(network.hosts.count == 2)
    }

    @Test func noMapWithoutGeoData() async {
        let network = await loaded()
        #expect(!network.hasMap)
        #expect(network.map == .empty)
        #expect(network.mapRows.isEmpty)
    }

    @Test func loadMoreAddsToTheHosts() async {
        let client = FakeNetworkClient()
        client.queue(AllEventsPage(items: [Self.item(2, host: "a.test")], nextCursor: "c1"))
        client.queue(
            AllEventsPage(
                items: [Self.item(1, host: "a.test", agent: "codex", secondsAgo: 5)],
                nextCursor: nil))
        let network = model(client)
        await network.refresh()
        #expect(network.canLoadMore)
        #expect(network.hosts.first?.requests == 1)
        await network.loadMore()
        #expect(!network.canLoadMore)
        #expect(network.hosts.first?.requests == 2)
        #expect(network.hosts.first?.agentIds == ["claude-code", "codex"])
    }

    @Test func emptyHostFallsBackToAddressThenUnknown() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        let rows = AllNetworkModel.hostRows(
            [Self.item(1, host: "", address: "8.8.8.8"), Self.item(2, host: "", address: nil)],
            geo: nil, today: calendar.startOfDay(for: Self.nowDate), calendar: calendar)
        #expect(Set(rows.map(\.host)) == ["8.8.8.8", "Unknown host"])
    }
}
