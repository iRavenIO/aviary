import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon that answers `allEvents` and `networkHosts` with the pages the test gives it, in
/// order.
final class FakeNetworkClient: AllEventsClient, NetworkHostsClient, @unchecked Sendable {
    private let lock = NSLock()
    private var pages: [AllEventsPage] = []
    private var hostPages: [Result<NetworkHostsPage, AviaryError>] = []
    private var seen: [AllEventsRequest] = []
    private var seenHosts: [NetworkHostsRequest] = []

    func queue(_ page: AllEventsPage) { lock.withLock { pages.append(page) } }
    func queueHosts(_ page: NetworkHostsPage) { lock.withLock { hostPages.append(.success(page)) } }
    func failHosts(_ error: AviaryError) { lock.withLock { hostPages.append(.failure(error)) } }
    var requests: [AllEventsRequest] { lock.withLock { seen } }
    var hostRequests: [NetworkHostsRequest] { lock.withLock { seenHosts } }

    func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage {
        lock.withLock {
            seen.append(request)
            return pages.isEmpty ? AllEventsPage(items: [], nextCursor: nil) : pages.removeFirst()
        }
    }

    func networkHosts(_ request: NetworkHostsRequest) async throws -> NetworkHostsPage {
        let next: Result<NetworkHostsPage, AviaryError> = lock.withLock {
            seenHosts.append(request)
            return hostPages.isEmpty
                ? .success(NetworkHostsPage(rows: [], nextCursor: nil)) : hostPages.removeFirst()
        }
        return try next.get()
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

    nonisolated static func host(
        _ host: String, requests: Int = 1, blocked: Int = 0, addresses: [String] = ["8.8.8.8"],
        secondsAgo: Int = 0, runs: Int = 1
    ) -> NetworkHostSummary {
        let ts = nowMicros - EpochMicroseconds(secondsAgo) * 1_000_000
        var buckets = Array(repeating: 0, count: NetworkHostSummary.bucketCount)
        buckets[23] = requests
        return NetworkHostSummary(
            host: host, runs: runs, requests: requests, blocked: blocked, bytesUp: 100,
            bytesDown: 2048, firstTs: ts - 1_000_000, lastTs: ts, buckets: buckets,
            addresses: addresses)
    }

    nonisolated static var sample: NetworkHostsPage {
        NetworkHostsPage(
            rows: [
                host("api.openai.com", requests: 3, blocked: 1, secondsAgo: 10, runs: 2),
                host(
                    "tracker.test", requests: 1, blocked: 1, addresses: ["20.0.0.1"],
                    secondsAgo: 30),
                host("old.test", requests: 2, addresses: [], secondsAgo: 90_000),
            ], nextCursor: nil, windowStart: 0, windowEnd: nowMicros, unplacedBlocked: 2)
    }

    private func model(_ client: FakeNetworkClient, geo: GeoData? = nil) -> AllNetworkModel {
        AllNetworkModel(client: client, geo: geo, now: { Self.nowDate }, timeZone: Self.utc)
    }

    private func loaded(geo: GeoData? = nil) async -> AllNetworkModel {
        let client = FakeNetworkClient()
        client.queueHosts(Self.sample)
        let network = model(client, geo: geo)
        await network.refresh()
        return network
    }

    @Test func asksForTwentyHostsAndAShortPageOfEventsForTheChoices() async {
        let client = FakeNetworkClient()
        await model(client).refresh()
        #expect(client.hostRequests.count == 1)
        #expect(client.hostRequests.first?.limit == 20)
        #expect(client.hostRequests.first?.cursor == nil)
        #expect(client.requests.count == 1)
        #expect(client.requests.first?.networkOnly == true)
        #expect(client.requests.first?.limit == AllNetworkModel.choicePageSize)
    }

    @Test func rowsCarryTheDaemonsCounts() async {
        let network = await loaded()
        #expect(network.hosts.map(\.id) == ["api.openai.com", "tracker.test", "old.test"])
        let api = network.hosts[0]
        #expect(api.requests == 3 && api.requestsText == "3 requests")
        #expect(api.runsText == "2 runs")
        #expect(api.blockedText == "1 blocked" && api.allowed == 2)
        #expect(api.bytesText == "2.0 KB down, 100 B up")
        #expect(api.lastText == "10:15:20" && api.lastSeenText == "Last seen 10:15:20")
        #expect(api.buckets.count == 24 && api.buckets[23] == 3)
        #expect(network.hosts[2].lastText == "2 Dec 09:15:30")
        #expect(network.hosts[2].blockedText == nil)
    }

    @Test func theUnplacedLineCountsOnlyBlockedRequestsWithoutAConnection() async {
        let network = await loaded()
        #expect(network.unplacedBlocked == 2)
        #expect(
            network.unplacedBlockedText
                == "2 blocked requests have no place: they were refused before any connection.")
        #expect(
            AllNetworkModel.unplacedText(1)
                == "1 blocked request has no place: it was refused before any connection.")
        #expect(AllNetworkModel.unplacedText(0) == nil)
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
        let last = client.hostRequests.last
        #expect(client.hostRequests.count == 3)
        #expect(last?.agentId == "codex" && last?.projectId == "api")
        #expect(last?.from == Self.nowMicros - 3_600_000_000)
        #expect(network.agentFilter == "codex" && network.timeRange == .lastHour)
    }

    @Test func theMapShowsThePlacesOfTheLoadedRows() async {
        let network = await loaded(geo: Self.geo)
        #expect(network.hasMap)
        #expect(Set(network.map.dots.map(\.code)) == ["US", "DE"])
        // old.test has no address: its two allowed requests are not placed.
        #expect(network.map.unlocated == 2)
        #expect(network.hosts[0].places == ["US"])
        network.placeFilter = "DE"
        #expect(network.hosts.map(\.id) == ["tracker.test"])
        network.placeFilter = "US"
        #expect(network.hosts.map(\.id) == ["api.openai.com"])
        network.placeFilter = nil
        // The map follows the rows that pass the chip.
        network.hostFilter = .allowed
        #expect(Set(network.map.dots.map(\.code)) == ["US"])
    }

    @Test func aHostWithPlacesIsNeverAnEmptyMap() async {
        let client = FakeNetworkClient()
        client.queueHosts(
            NetworkHostsPage(
                rows: [Self.host("api.anthropic.com", requests: 25, addresses: ["8.8.4.4"])],
                nextCursor: nil))
        let network = model(client, geo: Self.geo)
        await network.refresh()
        #expect(network.map.dots.map(\.code) == ["US"])
        #expect(network.map.dots.first?.connections == 25)
    }

    @Test func hoverGivesTheRowsPlaces() async {
        let network = await loaded(geo: Self.geo)
        #expect(network.hoveredPlaces.isEmpty)
        network.hoveredHost = "tracker.test"
        #expect(network.hoveredPlaces == ["DE"])
        network.hoveredHost = "old.test"
        #expect(network.hoveredPlaces.isEmpty)
    }

    /// No row hovered: the dots of every listed host. A hovered row: only its own dots, and no
    /// dot is chosen for it (no ring). Leaving the row brings every dot back.
    @Test func hoverLeavesOnlyTheRowsDots() async {
        let network = await loaded(geo: Self.geo)
        #expect(Set(network.shownMap.dots.map(\.code)) == ["US", "DE"])
        network.hoveredHost = "tracker.test"
        #expect(network.shownMap.dots.map(\.code) == ["DE"])
        #expect(network.placeFilter == nil)
        #expect(network.shownMap.unlocated == network.map.unlocated)
        network.hoveredHost = "old.test"
        #expect(network.shownMap.dots.isEmpty)
        network.hoveredHost = nil
        #expect(Set(network.shownMap.dots.map(\.code)) == ["US", "DE"])
        // A picked place keeps the other dots, so another can be picked.
        network.placeFilter = "DE"
        #expect(network.hosts.map(\.id) == ["tracker.test"])
        #expect(Set(network.shownMap.dots.map(\.code)) == ["US", "DE"])
        // The chip narrows the list, and the dots with it.
        network.placeFilter = nil
        network.hostFilter = .allowed
        #expect(network.shownMap.dots.map(\.code) == ["US"])
    }

    @Test func noMapWithoutGeoData() async {
        let network = await loaded()
        #expect(!network.hasMap)
        #expect(network.map == .empty)
        #expect(network.mapRows.isEmpty)
    }

    @Test func loadMoreAddsTheNextPageOnce() async {
        let client = FakeNetworkClient()
        client.queueHosts(NetworkHostsPage(rows: [Self.host("a.test")], nextCursor: "h1"))
        client.queueHosts(
            NetworkHostsPage(
                rows: [Self.host("a.test"), Self.host("b.test", secondsAgo: 5)], nextCursor: nil))
        let network = model(client)
        await network.refresh()
        #expect(network.canLoadMore)
        await network.loadMore()
        #expect(client.hostRequests.last?.cursor == "h1")
        #expect(!network.canLoadMore)
        #expect(network.hosts.map(\.id) == ["a.test", "b.test"])
    }

    @Test func aRefusedCursorStartsAgain() async {
        let client = FakeNetworkClient()
        client.queueHosts(NetworkHostsPage(rows: [Self.host("a.test")], nextCursor: "h1"))
        client.failHosts(AviaryError(.invalidState, message: "bad cursor"))
        client.queueHosts(NetworkHostsPage(rows: [Self.host("c.test")], nextCursor: nil))
        let network = model(client)
        await network.refresh()
        await network.loadMore()
        #expect(network.hosts.map(\.id) == ["c.test"])
        #expect(client.hostRequests.last?.cursor == nil)
    }

    @Test func emptyHostReadsUnknown() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        let row = AllNetworkModel.row(
            Self.host("", addresses: []), geo: nil,
            today: calendar.startOfDay(for: Self.nowDate), calendar: calendar)
        #expect(row.host == "Unknown host")
    }

    @Test func theSheetModelAsksForTheHostWithThePageFilters() async {
        let client = FakeNetworkClient()
        client.queueHosts(Self.sample)
        let network = model(client)
        await network.setAgent("codex")
        let sheet = network.requestsModel(for: network.hosts[0])
        #expect(sheet.request().host == "api.openai.com")
        #expect(sheet.request().agentId == "codex")
        #expect(sheet.request().limit == 50 && sheet.request().networkOnly)
    }

    @Test func theSheetListsOnlyWhatThePageFilterShows() async {
        let client = FakeNetworkClient()
        client.queueHosts(Self.sample)
        let network = model(client)
        await network.refresh()
        let row = network.hosts[0]
        #expect(network.requestsModel(for: row).request().kinds == nil)
        network.hostFilter = .blocked
        #expect(network.requestsModel(for: row).request().kinds == [.blocked])
        network.hostFilter = .allowed
        #expect(network.requestsModel(for: row).request().kinds == [.net])
        network.placeFilter = "somewhere"
        #expect(network.requestsModel(for: row).placeFilter == "somewhere")
    }
}
