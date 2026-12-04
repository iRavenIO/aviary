import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The Timeline of an agent run: joined tool rows, turn dividers, side calls, the scopes and one
/// feed shared by two models.
@MainActor @Suite struct TimelineTraceTests {
    private static func step(
        _ id: Int, _ kind: EventKind, _ summary: String, turn: Int = 1, toolUseId: String? = nil,
        status: EventStatus = .ok, extra: [String: RecordJSON] = [:], at seconds: Int = 0
    ) -> Event {
        var attrs: [String: RecordJSON] = ["turn": .int(Int64(turn))]
        for (key, value) in extra { attrs[key] = value }
        var event = EventFixtures.event(
            id, kind: kind, summary: summary, status: status, trust: .agent, attrs: attrs,
            at: seconds)
        event.toolUseId = toolUseId
        return event
    }

    private static func call(_ id: Int, _ key: String, turn: Int = 1) -> Event {
        step(
            id, .tool, "Bash {\"command\":\"ls\"}", turn: turn, toolUseId: key,
            status: .running, extra: ["phase": .string("call"), "tool": .string("Bash")])
    }

    private static func result(_ id: Int, _ key: String, status: EventStatus = .ok) -> Event {
        step(
            id, .tool, "file1 file2", toolUseId: key, status: status,
            extra: ["phase": .string("result")])
    }

    private func make(_ events: [Event], active: Bool = true) async -> RunTimelineModel {
        let client = FakeEventsClient()
        client.add(events)
        let model = RunTimelineModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: active,
            timeZone: EventFixtures.utc, sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refresh()
        return model
    }

    @Test func aCallAndItsResultAreOneRow() async {
        let model = await make([
            Self.step(1, .user, "Fix it"), Self.call(2, "a"), Self.result(3, "a"),
        ])
        #expect(model.rows.map(\.id) == [2, 1])
        let tool = model.rows[0]
        #expect(tool.summary == "Bash {\"command\":\"ls\"} \u{2192} file1 file2")
        #expect(!tool.isRunning && !tool.isError && tool.isIndented)
    }

    @Test func aCallWithoutAResultRunsOnlyWhileTheRunIsActive() async {
        let events = [Self.step(1, .user, "Fix it"), Self.call(2, "a")]
        #expect(await make(events).rows[0].isRunning)
        #expect(await make(events, active: false).rows[0].isRunning == false)
    }

    @Test func anErrorResultMakesTheRowRed() async {
        let model = await make([Self.call(1, "a"), Self.result(2, "a", status: .error)])
        #expect(model.rows.count == 1 && model.rows[0].isError)
    }

    @Test func aResultWithoutItsCallKeepsItsRow() async {
        let model = await make([Self.result(5, "lost")])
        #expect(model.rows.map(\.id) == [5])
    }

    @Test func contextEventsMakeNoRow() async {
        let model = await make([
            Self.step(1, .user, "Hi"),
            Self.step(2, .context, "", extra: ["contextTokens": .int(5)]),
        ])
        #expect(model.rows.map(\.id) == [1])
        #expect(model.totalCount == 2)
    }

    @Test func dividersMarkTheTurns() async {
        let model = await make([
            EventFixtures.event(1, kind: .lifecycle), Self.step(2, .user, "a", turn: 1),
            Self.step(3, .assistant, "b", turn: 1), Self.step(4, .user, "c", turn: 2),
            EventFixtures.net(5), Self.step(6, .assistant, "d", turn: 2),
        ])
        let ids = model.items.map(\.id)
        // Newest first (ruling L13): each divider stands above the newest row of its turn.
        #expect(
            ids == [
                "turn-2", "event-6", "event-5", "event-4", "turn-1", "event-3", "event-2",
                "event-1",
            ])
    }

    /// A network row whose time falls between two turns ends the newer turn's block, just
    /// above the older turn's divider.
    @Test func aNetworkRowBetweenTwoTurnsSitsAboveTheOlderDivider() async {
        var net = EventFixtures.net(9)
        net.ts = EventFixtures.base + 25_000_000
        let model = await make([
            Self.step(1, .user, "a", turn: 1, at: 10),
            Self.step(2, .assistant, "b", turn: 1, at: 20),
            Self.step(3, .user, "c", turn: 2, at: 30),
            Self.step(4, .assistant, "d", turn: 2, at: 40),
            net,
        ])
        #expect(
            model.items.map(\.id) == [
                "turn-2", "event-4", "event-3", "event-9", "turn-1", "event-2", "event-1",
            ])
    }

    /// A turn gets one divider only, even when a row of it is sorted into another turn.
    @Test func aTurnHasOneDividerEvenWhenItsRowsInterleave() async {
        let model = await make([
            Self.step(1, .user, "a", turn: 1, at: 10), Self.step(2, .user, "b", turn: 2, at: 20),
            Self.step(3, .assistant, "late", turn: 1, at: 30),
        ])
        let ids = model.items.map(\.id)
        #expect(ids == ["turn-1", "event-3", "turn-2", "event-2", "event-1"])
        #expect(Set(ids).count == ids.count)
    }

    @Test func sideCallsAreHiddenBehindTheToggle() async {
        let model = await make([
            Self.step(1, .user, "a"),
            Self.step(2, .assistant, "title", extra: ["side": .int(1)]),
            Self.step(3, .assistant, "answer"),
        ])
        #expect(model.rows.map(\.id) == [3, 1])
        model.showSideCalls = true
        #expect(model.rows.map(\.id) == [3, 2, 1])
    }

    @Test func scopesSplitAgentAndNetwork() async {
        let model = await make([
            EventFixtures.event(1, kind: .lifecycle), Self.step(2, .user, "a"),
            EventFixtures.net(3), Self.step(4, .system, "note"),
        ])
        #expect(model.rows.count == 4)
        model.scope = .agent
        #expect(model.rows.map(\.id) == [4, 2])
        model.scope = .network
        #expect(model.rows.map(\.id) == [3])
        #expect(model.rows.allSatisfy { !$0.isAgentStep })
    }

    @Test func twoModelsShareOneFeed() async {
        let client = FakeEventsClient()
        client.add([Self.step(1, .user, "a"), EventFixtures.net(2)])
        let feed = EventFeed(
            client: client, runId: EventFixtures.runId.rawValue,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        let timeline = RunTimelineModel(sharing: feed, runActive: true, timeZone: EventFixtures.utc)
        let network = RunNetworkModel(
            client: client, sharing: feed, runActive: true, timeZone: EventFixtures.utc)
        await feed.fetch()
        #expect(client.requestCount == 1)
        #expect(timeline.rows.map(\.id) == [2, 1])
        #expect(network.rows.map(\.id) == [2])
        // A shared model leaves the timer to the page.
        timeline.show()
        #expect(!feed.isPolling)
    }
}
