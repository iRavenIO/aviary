import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct RunNetworkModelTests {
    private func make(_ client: FakeEventsClient, gate: TickGate = TickGate()) -> RunNetworkModel {
        RunNetworkModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true,
            timeZone: EventFixtures.utc, sleep: { _ in await gate.wait() })
    }

    private func populate(_ client: FakeEventsClient) {
        client.add([
            EventFixtures.event(1, kind: .lifecycle, summary: "Run started", source: .hostVM),
            EventFixtures.net(2, host: "registry.npmjs.org", path: "/express"),
            EventFixtures.event(
                3, kind: .dns,
                attrs: ["host": .string("example.com"), "visibility": .string("metadata-only")]),
            EventFixtures.event(
                4, kind: .blocked, status: .blocked,
                attrs: ["host": .string("evil.test"), "reason": .string("not allowed")]),
            EventFixtures.net(5, host: "api.anthropic.com", path: "/v1/messages", method: "POST"),
        ])
    }

    @Test func asksOnlyForNetworkKinds() async {
        let client = FakeEventsClient()
        populate(client)
        let model = make(client)
        await model.refresh()
        #expect(client.requests[0].kinds == [.net, .dns, .blocked])
        #expect(client.requests[0].tail == 2000)
        #expect(model.rows.map(\.id) == [5, 4, 3, 2])
    }

    @Test func chipsFilterTheRows() async {
        let client = FakeEventsClient()
        populate(client)
        let model = make(client)
        await model.refresh()
        model.filter = .inspected
        #expect(model.rows.map(\.id) == [5, 2])
        model.filter = .metadataOnly
        #expect(model.rows.map(\.id) == [3])
        model.filter = .blocked
        #expect(model.rows.map(\.id) == [4])
        #expect(model.rows[0].reason == "not allowed")
        model.filter = .all
        #expect(model.rows.count == 4)
    }

    @Test func searchMatchesHostPathMethodAndReason() async {
        let client = FakeEventsClient()
        populate(client)
        let model = make(client)
        await model.refresh()
        model.searchText = "anthropic"
        #expect(model.rows.map(\.id) == [5])
        model.searchText = "express"
        #expect(model.rows.map(\.id) == [2])
        model.searchText = "not allowed"
        #expect(model.rows.map(\.id) == [4])
        model.searchText = "post"
        #expect(model.rows.map(\.id) == [5])
    }

    @Test func coverageComesFromItsOwnCall() async {
        let client = FakeEventsClient()
        client.setCoverage(
            NetworkCoverage(
                connections: 214, inspected: 198, metadataOnly: 14, blocked: 2,
                droppedIPv6Packets: 3))
        populate(client)
        let model = make(client)
        await model.refresh()
        #expect(model.coverage.connections == 214 && model.coverage.droppedIPv6Packets == 3)
        #expect(client.coverageCalls == 1)
    }

    @Test func pollsWhileShownAndReadsCoverageOnTheFirstTick() async {
        let client = FakeEventsClient()
        populate(client)
        let gate = TickGate()
        let model = make(client, gate: gate)
        model.show()
        await eventually { model.hasLoaded && client.coverageCalls == 1 }
        client.add([EventFixtures.net(6)])
        await gate.release()
        await eventually { model.rows.count == 5 }
        #expect(model.rows.first?.id == 6)
        #expect(client.requests.last?.afterId == 5)
        // Only every fourth poll reads the coverage.
        #expect(client.coverageCalls == 1)
        model.hide()
        #expect(!model.isPolling)
    }

    @Test func countsNewRowsWhileScrolledUp() async {
        let client = FakeEventsClient()
        populate(client)
        let model = make(client)
        await model.refresh()
        model.setFollowing(false)
        client.add([EventFixtures.net(6), EventFixtures.net(7)])
        await model.refresh()
        #expect(model.newEventCount == 2)
        model.setFollowing(true)
        #expect(model.newEventCount == 0)
    }

    @Test func blockedChipCountsOnlyPolicyBlocks() async {
        let client = FakeEventsClient()
        populate(client)
        client.add([
            EventFixtures.event(
                6, kind: .net, summary: "https slow.example:443 · timed out", status: .error,
                attrs: ["host": .string("slow.example")])
        ])
        let model = make(client)
        await model.refresh()
        model.filter = .blocked
        #expect(model.rows.map(\.id) == [4])
        model.filter = .all
        #expect(model.rows.first?.isError == true)
    }

    @Test func coverageIsReadOnceMoreWhenTheRunEnds() async {
        let client = FakeEventsClient()
        populate(client)
        let gate = TickGate()
        let model = make(client, gate: gate)
        model.show()
        await eventually { model.hasLoaded && client.coverageCalls == 1 }
        client.setCoverage(NetworkCoverage(connections: 9))
        client.state = .completed
        await gate.release()
        await eventually { !model.isPolling && model.coverage.connections == 9 }
        #expect(client.coverageCalls == 2)
    }

    @Test func anEndedRunReadsCoverageOnLoad() async {
        let client = FakeEventsClient()
        client.state = .completed
        client.setCoverage(NetworkCoverage(connections: 4))
        populate(client)
        let model = RunNetworkModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: false,
            timeZone: EventFixtures.utc, sleep: { _ in })
        model.show()
        await eventually { model.coverage.connections == 4 }
        #expect(model.coverage.connections == 4)
    }

    // MARK: Newest first (ruling L13)

    /// The net event (id 2, 27 s, ending at 40 s) is older than the tool event (id 1, 35 s);
    /// the table goes by time, newest on top, and a later net row goes above it.
    @Test func rowsGoByTimeNewestFirstNotById() async {
        let client = FakeEventsClient()
        client.add(RunTimelineModelTests.toolThenLateNet)
        var later = EventFixtures.net(3, host: "later.example")
        later.ts = EventFixtures.base + 36_000_000
        client.add([later])
        let model = make(client)
        await model.refresh()
        #expect(model.rows.map(\.id) == [3, 2])
        #expect(model.rows.map(\.time) == ["10:16:06", "10:15:57"])
    }

    @Test func newCountCountsALateRowWithAnOlderTime() async {
        let client = FakeEventsClient()
        var first = EventFixtures.net(1)
        first.ts = EventFixtures.base + 35_000_000
        client.add([first])
        let model = make(client)
        await model.refresh()
        model.setFollowing(false)
        var late = EventFixtures.net(2)
        late.ts = EventFixtures.base + 27_000_000
        client.add([late])
        await model.refresh()
        #expect(model.rows.map(\.id) == [1, 2])
        #expect(model.newEventCount == 1)
    }
}
