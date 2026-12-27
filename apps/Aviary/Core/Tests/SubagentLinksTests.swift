import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Subagent requests linked to `Agent` calls by their time windows (context and memory plan,
/// Q4), and the names the turns list takes from them.
@Suite struct SubagentLinksTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(
        _ id: Int, _ kind: EventKind, use: String? = nil, _ attrs: [String: RecordJSON]
    ) -> Event {
        Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: kind,
            source: .hostGateway, trust: .host, toolUseId: use, summary: "s", status: .ok,
            attrs: .object(attrs))
    }

    private static func call(_ id: Int, use: String, type: String) -> Event {
        event(
            id, .tool, use: use,
            [
                "tool": .string("Agent"), "phase": .string("call"),
                "input": .string("{\"subagent_type\":\"\(type)\"}"),
            ])
    }

    private static func result(_ id: Int, use: String) -> Event {
        event(id, .tool, use: use, ["tool": .string("Agent"), "phase": .string("result")])
    }

    private static func sub(_ id: Int, tokens: Int64 = 10_000) -> Event {
        event(
            id, .context,
            [
                "requestClass": .string("subagent"), TraceKeys.contextTokens: .int(tokens),
                TraceKeys.contextWindow: .int(200_000),
            ])
    }

    @Test func aRequestInsideTheWindowBelongsToTheCall() {
        let calls = SubagentLinks.calls(events: [
            Self.sub(1), Self.call(2, use: "a", type: "Explore"), Self.sub(3), Self.sub(4),
            Self.result(5, use: "a"), Self.sub(6),
        ])
        #expect(calls.count == 1)
        #expect(calls[0].requestIds == [3, 4])
        #expect(calls[0].requestCount == 2)
        #expect(!calls[0].hasShared)
    }

    @Test func aCallWithNoResultYetKeepsEveryLaterRequest() {
        let calls = SubagentLinks.calls(events: [
            Self.call(1, use: "a", type: "Explore"), Self.sub(2), Self.sub(3),
        ])
        #expect(calls[0].requestIds == [2, 3])
        #expect(calls[0].row.isRunning)
    }

    @Test func overlappingWindowsShareARequest() {
        let calls = SubagentLinks.calls(events: [
            Self.call(1, use: "a", type: "Explore"), Self.sub(2),
            Self.call(3, use: "b", type: "Plan"), Self.sub(4), Self.result(5, use: "a"),
            Self.sub(6), Self.result(7, use: "b"),
        ])
        #expect(calls.map(\.requestIds) == [[2, 4], [4, 6]])
        #expect(calls[0].shared == [4])
        #expect(calls[1].shared == [4])
        let names = SubagentLinks.names(calls)
        #expect(names[2] == "Explore")
        #expect(names[4] == "Explore or Plan (shared window)")
        #expect(names[6] == "Plan")
    }

    @Test func noCallsGivesNothing() {
        #expect(SubagentLinks.calls(events: [Self.sub(1)]).isEmpty)
        #expect(SubagentLinks.names([]).isEmpty)
    }

    @Test func theNowSeriesIsTheNewestRequestAsAMainOne() throws {
        let events = [
            Self.call(1, use: "a", type: "Explore"), Self.sub(2, tokens: 5_000),
            Self.sub(3, tokens: 9_000),
        ]
        let calls = SubagentLinks.calls(events: events)
        let series = try #require(SubagentLinks.nowSeries(call: calls[0], events: events))
        #expect(series.tokens == 9_000)
        #expect(series.newestMain?.id == 3)
        let none = SubagentLinks.calls(events: [Self.call(1, use: "a", type: "Explore")])
        #expect(SubagentLinks.nowSeries(call: none[0], events: []) == nil)
    }

    @Test func theTurnsListNamesSubagentLinesByTheirCall() {
        let events = [
            Self.call(1, use: "a", type: "Explore"),
            Self.event(
                2, .context,
                [TraceKeys.contextTokens: .int(10_000), TraceKeys.turn: .int(1)]),
            Self.sub(3), Self.result(4, use: "a"), Self.sub(5),
        ]
        let series = ContextSeries(events: events)
        let timeline = ContextTimeline(
            series: series, subagentNames: SubagentLinks.names(SubagentLinks.calls(events: events)))
        let titles = timeline.turns.flatMap(\.lines).map(ContextTimelineText.title)
        #expect(titles.contains("Explore"))
        #expect(titles.contains("Subagent"))
    }

    /// The sweep gives what a plain check of every request against every window gives.
    @Test func theSweepMatchesTheDirectCheck() {
        var events: [Event] = []
        var id = 1
        var open: [(use: String, start: Int)] = []
        for n in 0..<40 {
            events.append(Self.call(id, use: "u\(n)", type: "T\(n)"))
            open.append(("u\(n)", id))
            id += 1
            for _ in 0..<(n % 3) {
                events.append(Self.sub(id))
                id += 1
            }
            if n % 2 == 1, let closing = open.first {
                events.append(Self.result(id, use: closing.use))
                id += 1
                open.removeFirst()
            }
        }
        let calls = SubagentLinks.calls(events: events)
        var results: [String: Int] = [:]
        for event in events where EventRows.isToolResult(event) {
            if let use = event.toolUseId { results[use] = event.id }
        }
        let requests = events.filter { $0.kind == .context }.map(\.id)
        let uses = Dictionary(
            events.compactMap { e in e.toolUseId.map { (e.id, $0) } },
            uniquingKeysWith: { a, _ in a })
        var counts: [Int: Int] = [:]
        var expected: [[Int]] = []
        for call in calls {
            let end = uses[call.id].flatMap { results[$0] } ?? Int.max
            let ids = requests.filter { $0 > call.id && $0 < end }
            expected.append(ids)
            for r in ids { counts[r, default: 0] += 1 }
        }
        #expect(calls.map(\.requestIds) == expected)
        for call in calls {
            #expect(call.shared == Set(call.requestIds.filter { (counts[$0] ?? 0) > 1 }))
        }
    }
}
