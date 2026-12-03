import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The Timeline of an agent run: joined tool rows, turn dividers, side calls, the scopes and one
/// feed shared by two models.
@MainActor @Suite struct TimelineTraceTests {
    private static func step(
        _ id: Int, _ kind: EventKind, _ summary: String, turn: Int = 1, toolUseId: String? = nil,
        status: EventStatus = .ok, extra: [String: RecordJSON] = [:]
    ) -> Event {
        var attrs: [String: RecordJSON] = ["turn": .int(Int64(turn))]
        for (key, value) in extra { attrs[key] = value }
        var event = EventFixtures.event(
            id, kind: kind, summary: summary, status: status, trust: .agent, attrs: attrs)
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
        #expect(model.rows.map(\.id) == [1, 2])
        let tool = model.rows[1]
        #expect(tool.summary == "Bash {\"command\":\"ls\"} \u{2192} file1 file2")
        #expect(!tool.isRunning && !tool.isError && tool.isIndented)
    }

    @Test func aCallWithoutAResultRunsOnlyWhileTheRunIsActive() async {
        let events = [Self.step(1, .user, "Fix it"), Self.call(2, "a")]
        #expect(await make(events).rows[1].isRunning)
        #expect(await make(events, active: false).rows[1].isRunning == false)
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
        #expect(
            ids == [
                "event-1", "turn-1", "event-2", "event-3", "turn-2", "event-4", "event-5",
                "event-6",
            ])
    }

    @Test func sideCallsAreHiddenBehindTheToggle() async {
        let model = await make([
            Self.step(1, .user, "a"),
            Self.step(2, .assistant, "title", extra: ["side": .int(1)]),
            Self.step(3, .assistant, "answer"),
        ])
        #expect(model.rows.map(\.id) == [1, 3])
        model.showSideCalls = true
        #expect(model.rows.map(\.id) == [1, 2, 3])
    }

    @Test func scopesSplitAgentAndNetwork() async {
        let model = await make([
            EventFixtures.event(1, kind: .lifecycle), Self.step(2, .user, "a"),
            EventFixtures.net(3), Self.step(4, .system, "note"),
        ])
        #expect(model.rows.count == 4)
        model.scope = .agent
        #expect(model.rows.map(\.id) == [2, 4])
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
        #expect(timeline.rows.map(\.id) == [1, 2])
        #expect(network.rows.map(\.id) == [2])
        // A shared model leaves the timer to the page.
        timeline.show()
        #expect(!feed.isPolling)
    }
}
