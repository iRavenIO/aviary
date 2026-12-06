import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct NetworkMapTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    /// 8.0.0.0 to 8.255.255.255 is US; 20.0.0.0 and up is DE; the rest has no country.
    private static var geo: GeoData {
        let table = GeoTable(data: TinyGeo.standard)!
        let data = mapData()
        return GeoData(table: table, map: GeoMap(data: data)!)
    }

    /// A map with two places and no land.
    private static func mapData() -> Data {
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
        return Data(out)
    }

    private static func connection(
        _ id: Int, _ kind: EventKind = .net, address: String?, host: String = "h.test",
        up: Int64 = 0, down: Int64 = 0, status: EventStatus = .ok
    ) -> Event {
        var attrs: [String: RecordJSON] = [
            "host": .string(host), "bytesUp": .int(up), "bytesDown": .int(down),
        ]
        if let address { attrs["address"] = .string(address) }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(id) * 1_000_000, kind: kind,
            source: .hostGateway, trust: .host, summary: "s", status: status, attrs: .object(attrs))
    }

    @Test func groupsConnectionsByCountry() {
        let events = [
            Self.connection(1, address: "8.8.8.8", host: "a.test", up: 100, down: 900),
            Self.connection(2, address: "8.8.4.4", host: "a.test", up: 10, down: 0),
            Self.connection(3, address: "8.1.1.1", host: "b.test", down: 50),
            Self.connection(4, address: "20.0.0.1", host: "c.test", up: 5),
        ]
        let summary = NetworkMapModel.summarize(events: events, geo: Self.geo)
        #expect(summary.total == 4 && summary.unlocated == 0 && summary.unlocatedText == nil)
        let us = summary.dots.first { $0.code == "US" }
        #expect(us?.connections == 3 && us?.bytes == 1060)
        #expect(us?.hosts == ["a.test", "b.test"] && us?.hostCount == 2)
        #expect(us?.name == "United States" && us?.longitude == -98)
        // The bigger dot has the bigger weight, and weights stay in 0 to 1.
        let de = summary.dots.first { $0.code == "DE" }
        #expect((us?.weight ?? 0) > (de?.weight ?? 1))
        #expect(summary.dots.allSatisfy { $0.weight >= 0 && $0.weight <= 1 })
        #expect(summary.dots.first?.code == "US")
    }

    @Test func connectionsWithNoCountryAreCountedNotDrawn() {
        let events = [
            Self.connection(1, address: "8.8.8.8"),
            Self.connection(2, address: "10.0.0.1"),
            Self.connection(3, address: "127.0.0.1"),
            Self.connection(4, address: "9.1.1.1"),
            Self.connection(5, address: nil),
            Self.connection(6, address: "garbage"),
            Self.connection(7, .dns, address: "10.0.0.1"),
            Self.event(8),
        ]
        let summary = NetworkMapModel.summarize(events: events, geo: Self.geo)
        #expect(summary.dots.map(\.code) == ["US"])
        #expect(summary.unlocated == 5 && summary.total == 6)
        #expect(summary.unlocatedText?.hasPrefix("5 connections have no place") == true)
    }

    @Test func blockedConnectionsAreMarked() {
        let events = [
            Self.connection(1, address: "8.8.8.8"),
            Self.connection(2, .blocked, address: "8.8.8.8", status: .blocked),
            Self.connection(3, address: "20.0.0.1"),
        ]
        let summary = NetworkMapModel.summarize(events: events, geo: Self.geo)
        #expect(summary.dots.first { $0.code == "US" }?.blocked == 1)
        #expect(summary.dots.first { $0.code == "DE" }?.blocked == 0)
        #expect(summary.dots.first { $0.code == "US" }?.summary.hasSuffix("1 blocked") == true)
    }

    @Test func hugeByteCountsDoNotOverflow() {
        let events = [
            Self.connection(1, address: "8.8.8.8", up: Int64.max, down: Int64.max),
            Self.connection(2, address: "8.8.8.8", up: Int64.max),
        ]
        let summary = NetworkMapModel.summarize(events: events, geo: Self.geo)
        #expect(summary.dots.first?.connections == 2)
    }

    @Test func noEventsGiveNoDots() {
        #expect(NetworkMapModel.summarize(events: [], geo: Self.geo) == .empty)
    }

    private static func event(_ id: Int) -> Event {
        Event(
            runId: runId, id: id, ts: 1, kind: .lifecycle, source: .hostGateway, trust: .host,
            summary: "s", status: .ok)
    }

    // MARK: The Network tab's model

    @Test func aCountryFiltersTheRowsAndTheMapKeepsItsDots() async {
        let client = FakeEventsClient()
        client.add([
            Self.connection(1, address: "8.8.8.8"), Self.connection(2, address: "20.0.0.1"),
            Self.connection(3, address: "8.1.1.1"), Self.connection(4, address: nil),
        ])
        let model = RunNetworkModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true, geo: Self.geo,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refresh()
        #expect(model.hasMap && model.rows.count == 4)
        model.placeFilter = "US"
        #expect(model.rows.map(\.id) == [3, 1])
        // The map still shows every country, so the person can pick another.
        #expect(model.map.dots.count == 2 && model.map.unlocated == 1)
        model.placeFilter = nil
        #expect(model.rows.count == 4)
        #expect(model.rows.first { $0.id == 2 }?.country == "DE")
    }

    @Test func noMapDataMeansNoMap() async {
        let client = FakeEventsClient()
        client.add([Self.connection(1, address: "8.8.8.8")])
        let model = RunNetworkModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refresh()
        #expect(!model.hasMap && model.map == .empty && model.rows.first?.country == nil)
    }

    // MARK: Cities

    private static var cityGeo: GeoData {
        GeoData(
            table: GeoTable(data: TinyGeo.standard)!, map: GeoMap(data: mapData())!,
            cities: CityTable(data: TinyCity.standard))
    }

    @Test func cityDotsGroupByCityAndShowCityRegionCountry() {
        let connections = [
            MapConnection(address: "8.8.8.8", name: "a.test", connections: 2, bytes: 1000),
            MapConnection(address: "8.1.1.1", name: "b.test", connections: 1, bytes: 500),
            // A second range with the same place is the same dot.
            MapConnection(address: "45.1.1.1", name: "a.test", connections: 3, bytes: 10),
            MapConnection(address: "20.0.0.9", name: "c.test", connections: 1, blocked: 1),
            MapConnection(address: "2001:db8::7", name: "d.test", connections: 1),
        ]
        let summary = NetworkMapModel.summarize(connections: connections, geo: Self.cityGeo)
        #expect(summary.precision == .city && summary.total == 8 && summary.unlocated == 0)
        let sanDiego = summary.dots.first { $0.name == "San Diego, California, United States" }
        #expect(sanDiego?.connections == 6 && sanDiego?.bytes == 1510 && sanDiego?.isCity == true)
        #expect(sanDiego?.latitude == 32.7349 && sanDiego?.longitude == -117.097)
        #expect(sanDiego?.hosts == ["a.test", "b.test"])
        let frankfurt = summary.dots.first { $0.name.hasPrefix("Frankfurt am Main, Hesse") }
        // The IPv4 and the IPv6 range both name Frankfurt: one dot.
        #expect(
            frankfurt?.connections == 2 && frankfurt?.blocked == 1 && frankfurt?.countryCode == "DE"
        )
        #expect(summary.dots.count == 2)
        #expect(Set(summary.dots.map(\.id)).count == 2)
    }

    @Test func aPlaceWithNoPointFallsBackToItsCountry() {
        let connections = [
            MapConnection(address: "30.0.0.5", name: "x.test"),
            MapConnection(address: "20.0.0.5", name: "y.test"),
        ]
        let summary = NetworkMapModel.summarize(connections: connections, geo: Self.cityGeo)
        let germany = summary.dots.first { $0.id == "DE" }
        #expect(germany?.name == "Germany" && germany?.isCity == false && germany?.connections == 1)
        #expect(summary.dots.count == 2)
    }

    @Test func withoutTheCityFileThePlacesAreCountries() {
        let geo = GeoData(
            table: GeoTable(data: TinyGeo.standard)!, map: GeoMap(data: Self.mapData())!)
        #expect(!geo.hasCities)
        let summary = NetworkMapModel.summarize(
            connections: [
                MapConnection(address: "8.8.8.8"), MapConnection(address: "8.1.1.1"),
                MapConnection(address: "20.1.1.1"),
            ], geo: geo)
        #expect(summary.precision == .country)
        #expect(Set(summary.dots.map(\.id)) == ["US", "DE"])
        #expect(geo.resolve(address: "8.8.8.8")?.title == "United States")
    }

    @Test func aCityFileThatKnowsNothingFallsBackToTheCountryTable() {
        // 9.x is unknown to the city file; the country table has no country for it either.
        #expect(Self.cityGeo.resolve(address: "9.1.1.1") == nil)
        // 200.x is not in the city file's last range? It is (45.0.0.0 and up), so it is a city.
        #expect(Self.cityGeo.resolve(address: "200.1.1.1")?.isCity == true)
        #expect(Self.cityGeo.resolve(address: "10.0.0.1") == nil)
        #expect(Self.cityGeo.resolve(address: "garbage") == nil)
    }

    @Test func eventsAndDestinationsFillTheSameInput() {
        let fromEvents = NetworkMapModel.connections(from: [
            Self.connection(1, address: "8.8.8.8", host: "a.test", up: 5, down: 6),
            Self.connection(2, .blocked, address: nil, status: .blocked),
            Self.event(3),
        ])
        #expect(
            fromEvents == [
                MapConnection(address: "8.8.8.8", name: "a.test", connections: 1, bytes: 11),
                MapConnection(address: nil, name: "h.test", connections: 1, bytes: 0, blocked: 1),
            ])
        // Negative numbers from another source are held at zero.
        let odd = MapConnection(address: "8.8.8.8", connections: -4, bytes: -1, blocked: -2)
        #expect(odd.connections == 0 && odd.bytes == 0 && odd.blocked == 0)
    }

    @Test func aCityFilterLimitsTheRows() async {
        let client = FakeEventsClient()
        client.add([
            Self.connection(1, address: "8.8.8.8"), Self.connection(2, address: "20.0.0.1"),
            Self.connection(3, address: "45.0.0.1"),
        ])
        let model = RunNetworkModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true, geo: Self.cityGeo,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refresh()
        let city = model.map.dots.first { $0.name.hasPrefix("San Diego") }?.id
        model.placeFilter = city
        #expect(model.rows.map(\.id) == [3, 1])
        #expect(model.rows.first?.country == "US")
    }

    // MARK: The daemon's destinations

    private func model(
        events: [Event], coverage: NetworkCoverage, geo: GeoData? = nil
    ) async -> RunNetworkModel {
        let client = FakeEventsClient()
        client.add(events)
        client.setCoverage(coverage)
        let model = RunNetworkModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true,
            geo: geo ?? Self.geo, sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refresh()
        return model
    }

    /// Rows whose addresses are from the gateway's DNS pool, as the real events are.
    private static var poolEvents: [Event] {
        [
            connection(1, address: "198.18.0.5", host: "a.test"),
            connection(2, address: "198.18.0.6", host: "b.test"),
            connection(3, address: "198.19.1.9", host: "a.test"),
        ]
    }

    @Test func theMapComesFromTheDaemonsDestinationsWhenTheyAreThere() async {
        let coverage = NetworkCoverage(
            connections: 3,
            destinations: [
                NetworkDestination(
                    address: "8.8.8.8", name: "a.test", connections: 2, bytes: 900, blocked: 0),
                NetworkDestination(
                    address: "20.1.1.1", name: "b.test", connections: 1, bytes: 10, blocked: 1),
                NetworkDestination(
                    address: "10.1.1.1", name: nil, connections: 4, bytes: 0, blocked: 0),
            ])
        let model = await model(events: Self.poolEvents, coverage: coverage)
        #expect(Set(model.map.dots.map(\.id)) == ["US", "DE"])
        #expect(model.map.dots.first { $0.id == "US" }?.connections == 2)
        #expect(model.map.dots.first { $0.id == "DE" }?.blocked == 1)
        #expect(model.map.unlocated == 4 && model.map.total == 7)
        // A click on a dot limits the rows by host name: the rows hold no real address.
        model.placeFilter = "US"
        #expect(model.rows.map(\.id) == [3, 1])
        model.placeFilter = "DE"
        #expect(model.rows.map(\.id) == [2])
        model.placeFilter = nil
        #expect(model.rows.count == 3)
    }

    /// No row hovered: the dots of every listed row. A hovered row: only its own dots, with no
    /// place chosen for it (no ring). Leaving the row brings every dot back.
    @Test func hoverLeavesOnlyTheRowsDotsAndTheListDecidesTheRest() async {
        let coverage = NetworkCoverage(
            connections: 3,
            destinations: [
                NetworkDestination(
                    address: "8.8.8.8", name: "a.test", connections: 2, bytes: 900, blocked: 0),
                NetworkDestination(
                    address: "20.1.1.1", name: "b.test", connections: 1, bytes: 10, blocked: 0),
            ])
        let model = await model(events: Self.poolEvents, coverage: coverage)
        #expect(Set(model.shownMap.dots.map(\.id)) == ["US", "DE"])
        model.hoveredRow = 2
        #expect(model.shownMap.dots.map(\.id) == ["DE"])
        #expect(model.placeFilter == nil && model.rows.count == 3)
        model.hoveredRow = 1
        #expect(model.shownMap.dots.map(\.id) == ["US"])
        model.hoveredRow = nil
        #expect(Set(model.shownMap.dots.map(\.id)) == ["US", "DE"])
        // The search narrows the list, and the dots with it.
        model.searchText = "b.test"
        #expect(model.shownMap.dots.map(\.id) == ["DE"])
        model.searchText = ""
        // A picked place keeps the other dots, so another can be picked.
        model.placeFilter = "US"
        #expect(Set(model.shownMap.dots.map(\.id)) == ["US", "DE"])
        // Without the daemon's destinations a row's own place decides.
        let older = await self.model(
            events: [
                Self.connection(1, address: "8.8.8.8", host: "a.test"),
                Self.connection(2, address: "20.1.1.1", host: "b.test"),
            ], coverage: NetworkCoverage(destinations: nil))
        #expect(Set(older.shownMap.dots.map(\.id)) == ["US", "DE"])
        older.hoveredRow = 1
        #expect(older.shownMap.dots.map(\.id) == ["US"])
    }

    @Test func anEmptyListOfDestinationsMeansNoPublicAddress() async {
        let model = await model(
            events: Self.poolEvents, coverage: NetworkCoverage(destinations: []))
        #expect(model.map.dots.isEmpty && model.map.total == 0)
    }

    @Test func anOlderDaemonLeavesTheMapToTheEvents() async {
        let events = [
            Self.connection(1, address: "8.8.8.8", host: "a.test"),
            Self.connection(2, address: "20.0.0.1", host: "b.test"),
        ]
        let model = await model(events: events, coverage: NetworkCoverage(destinations: nil))
        #expect(Set(model.map.dots.map(\.id)) == ["US", "DE"])
        model.placeFilter = "DE"
        #expect(model.rows.map(\.id) == [2])
    }

    @Test func poolAddressesInEventsAreNotPlaces() async {
        #expect(GeoAddress.parse("198.18.0.1") == nil)
        #expect(GeoAddress.parse("198.19.255.255") == nil)
        #expect(GeoAddress.parse("198.17.255.255") != nil)
        #expect(GeoAddress.parse("198.20.0.1") != nil)
        let model = await model(
            events: Self.poolEvents, coverage: NetworkCoverage(destinations: nil))
        #expect(model.map.dots.isEmpty && model.map.unlocated == 3)
    }

    @Test func theMapFollowsTheDestinationsWhenTheyChange() async {
        let client = FakeEventsClient()
        client.add(Self.poolEvents)
        client.setCoverage(NetworkCoverage(destinations: []))
        let model = RunNetworkModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true, geo: Self.geo,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refresh()
        #expect(model.map.dots.isEmpty)
        client.setCoverage(
            NetworkCoverage(destinations: [
                NetworkDestination(
                    address: "8.8.8.8", name: "a.test", connections: 1, bytes: 1, blocked: 0)
            ]))
        await model.refresh()
        #expect(model.map.dots.map(\.id) == ["US"])
    }

    // MARK: One range for the page

    @Test func aRangeLimitsTheRowsAndBuildsTheMapFromEventsJoinedByHost() async {
        let events = [
            Self.connection(1, address: "198.18.0.5", host: "a.test", up: 10, down: 90),
            Self.connection(2, address: "198.18.0.6", host: "b.test", up: 1, down: 1),
            Self.connection(3, address: "198.18.0.7", host: "a.test", up: 5, down: 5),
        ]
        let coverage = NetworkCoverage(
            destinations: [
                NetworkDestination(
                    address: "8.8.8.8", name: "a.test", connections: 2, bytes: 110, blocked: 0),
                NetworkDestination(
                    address: "20.1.1.1", name: "b.test", connections: 1, bytes: 2, blocked: 0),
            ])
        let model = await model(events: events, coverage: coverage)
        #expect(model.map.total == 3 && !model.map.joinedByHost)
        // The events are one second apart: ids 1 and 2 are in the range, id 3 is not.
        model.timeRange = TraceTimeRange(start: 500_000, end: 2_500_000)
        #expect(model.rows.map(\.id) == [2, 1])
        #expect(model.map.joinedByHost)
        #expect(model.map.dots.first { $0.id == "US" }?.connections == 1)
        #expect(model.map.dots.first { $0.id == "US" }?.bytes == 100)
        #expect(model.map.dots.first { $0.id == "DE" }?.connections == 1)
        #expect(model.map.total == 2)
        // A place picked inside the range goes by host name, and its hosts mark the lanes.
        model.placeFilter = "US"
        #expect(model.rows.map(\.id) == [1])
        #expect(model.selectedPlaceHosts == ["a.test"])
        let times = TraceLanes.hostEventTimes(events: events, hosts: model.selectedPlaceHosts)
        #expect(times == [1_000_000, 3_000_000])
        model.timeRange = nil
        #expect(model.rows.map(\.id) == [3, 1] && !model.map.joinedByHost)
    }

    @Test func aRangeWithoutDestinationsUsesTheEventsOwnAddresses() async {
        let events = [
            Self.connection(1, address: "8.8.8.8", host: "a.test"),
            Self.connection(2, address: "20.0.0.1", host: "b.test"),
        ]
        let model = await model(events: events, coverage: NetworkCoverage(destinations: nil))
        model.timeRange = TraceTimeRange(start: 1_500_000, end: 2_500_000)
        #expect(model.map.dots.map(\.id) == ["DE"] && !model.map.joinedByHost)
    }

    @Test func noHostsMarkNothing() {
        #expect(TraceLanes.hostEventTimes(events: Self.poolEvents, hosts: []).isEmpty)
    }
}
