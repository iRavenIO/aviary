import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The detail sheet of one host (amendment C67, point 11): pages of 50 through the `host`
/// filter, the map of the loaded requests, and the place of a hovered request.
@MainActor
struct HostRequestsModelTests {
    private typealias T = AllNetworkModelTests

    private func model(_ client: FakeNetworkClient, geo: GeoData? = nil) -> HostRequestsModel {
        HostRequestsModel(
            client: client, host: "api.openai.com", from: 5, agentId: "codex", geo: geo,
            now: { T.nowDate }, timeZone: T.utc)
    }

    private func items(_ ids: ClosedRange<Int>, address: String? = "8.8.8.8") -> [AllEventsItem] {
        ids.reversed().map { T.item($0, host: "api.openai.com", address: address) }
    }

    @Test func firstPageAsksForFiftyRequestsOfTheHost() async {
        let client = FakeNetworkClient()
        client.queue(AllEventsPage(items: items(1...3), nextCursor: nil))
        let sheet = model(client)
        await sheet.refresh()
        let request = client.requests.first
        #expect(request?.host == "api.openai.com" && request?.limit == 50)
        #expect(request?.networkOnly == true && request?.from == 5 && request?.agentId == "codex")
        #expect(request?.totals == false)
        #expect(sheet.rows.count == 3 && sheet.hasLoaded)
        #expect(!sheet.canLoadMore)
    }

    @Test func loadMoreAppendsEachRequestOnce() async {
        let client = FakeNetworkClient()
        client.queue(AllEventsPage(items: items(3...4), nextCursor: "c1"))
        client.queue(AllEventsPage(items: items(1...3), nextCursor: nil))
        let sheet = model(client)
        await sheet.refresh()
        #expect(sheet.canLoadMore)
        await sheet.loadMore()
        #expect(client.requests.last?.cursor == "c1")
        #expect(client.requests.last?.host == "api.openai.com")
        #expect(sheet.rows.count == 4 && sheet.items.count == 4)
        #expect(!sheet.canLoadMore)
    }

    @Test func mapAndHoverFollowTheLoadedRequests() async {
        let client = FakeNetworkClient()
        client.queue(
            AllEventsPage(
                items: [
                    T.item(2, host: "api.openai.com", address: "20.0.0.1"),
                    T.item(1, host: "api.openai.com", address: nil, kind: .blocked),
                ], nextCursor: nil))
        let sheet = model(client, geo: T.geo)
        await sheet.refresh()
        #expect(sheet.map.dots.map(\.code) == ["DE"])
        #expect(sheet.map.unlocated == 1)
        #expect(sheet.hoveredPlace == nil)
        #expect(sheet.shownMap.dots.map(\.code) == ["DE"])
        sheet.hoveredId = sheet.rows[0].id
        #expect(sheet.hoveredPlace == "DE")
        #expect(sheet.shownMap.dots.map(\.code) == ["DE"])
        // A hovered request with no place leaves no dot.
        sheet.hoveredId = sheet.rows[1].id
        #expect(sheet.hoveredPlace == nil)
        #expect(sheet.shownMap.dots.isEmpty && sheet.shownMap.unlocated == 1)
        sheet.hoveredId = nil
        #expect(sheet.shownMap.dots.map(\.code) == ["DE"])
        sheet.placeFilter = "DE"
        #expect(sheet.shownRows.map(\.id) == [sheet.rows[0].id])
        sheet.selectedId = sheet.rows[1].id
        #expect(sheet.selectedItem?.event.id == 1)
    }

    @Test func noClientLoadsNothing() async {
        let sheet = HostRequestsModel(client: nil, host: "a.test")
        await sheet.refresh()
        #expect(sheet.rows.isEmpty && sheet.hasLoaded && !sheet.canLoadMore)
    }
}
