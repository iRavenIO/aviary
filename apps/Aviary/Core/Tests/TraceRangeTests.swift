import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The time range over the lanes: dragging maps places to time in every view, and the rows
/// follow the range.
@MainActor @Suite struct TraceRangeTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(
        _ id: Int, _ kind: EventKind, seconds: Double, end: Double? = nil, turn: Int,
        toolUseId: String? = nil, status: EventStatus = .ok, _ attrs: [String: RecordJSON] = [:]
    ) -> Event {
        var all = attrs
        all["turn"] = .int(Int64(turn))
        var e = Event(
            runId: runId, id: id, ts: EpochMicroseconds(seconds * 1_000_000),
            endTs: end.map { EpochMicroseconds($0 * 1_000_000) }, kind: kind,
            source: .hostGateway, trust: .agent, toolUseId: toolUseId, summary: "s",
            status: status, attrs: .object(all))
        e.toolUseId = toolUseId
        return e
    }

    /// Turn 1: 0 to 8 s. Turn 2: 10 to 14 s.
    private static let run: [Event] = [
        event(1, .user, seconds: 0, turn: 1),
        event(2, .context, seconds: 5, turn: 1, ["durationMs": .int(4000)]),
        event(
            3, .tool, seconds: 5, turn: 1, toolUseId: "a", status: .running,
            ["phase": .string("call")]),
        event(
            4, .tool, seconds: 8, turn: 1, toolUseId: "a", ["phase": .string("result")]),
        event(5, .user, seconds: 10, turn: 2),
        event(6, .context, seconds: 14, turn: 2, ["durationMs": .int(2000)]),
    ]

    private static func seconds(_ micros: EpochMicroseconds?) -> Double? {
        micros.map { Double($0) / 1e6 }
    }

    @Test func aDurationDragGivesTheTimeUnderIt() {
        let layout = TraceLanes.layout(events: Self.run, mode: .duration)
        let range = layout.timeRange(from: 2, to: 9)
        #expect(Self.seconds(range?.start) == 2 && Self.seconds(range?.end) == 9)
        // A drag the other way gives the same span.
        #expect(layout.timeRange(from: 9, to: 2) == range)
        // Past the ends it is held to the run.
        let all = layout.timeRange(from: -5, to: 500)
        #expect(Self.seconds(all?.start) == 0 && Self.seconds(all?.end) == 14)
    }

    @Test func aTurnsDragOverWholeTurnsKeepsThemWhole() {
        let layout = TraceLanes.layout(events: Self.run, mode: .turns)
        let second = layout.timeRange(from: 1, to: 2)
        #expect(Self.seconds(second?.start) == 10 && Self.seconds(second?.end) == 14)
        let first = layout.timeRange(from: 0, to: 1)
        #expect(Self.seconds(first?.start) == 0 && Self.seconds(first?.end) == 8)
        let both = layout.timeRange(from: 0, to: 2)
        #expect(Self.seconds(both?.start) == 0 && Self.seconds(both?.end) == 14)
    }

    @Test func aCallsDragOverOneCallGivesThatCallsTime() {
        let layout = TraceLanes.layout(events: Self.run, mode: .calls)
        let second = layout.timeRange(from: 1, to: 2)
        #expect(Self.seconds(second?.start) == 5 && Self.seconds(second?.end) == 14)
    }

    @Test func aRangeComesBackAsPlacesToDraw() {
        let layout = TraceLanes.layout(events: Self.run, mode: .duration)
        let range = TraceTimeRange(start: 2_000_000, end: 9_000_000)
        #expect(layout.places(of: range) == 2...9)
        let turns = TraceLanes.layout(events: Self.run, mode: .turns)
        let second = TraceTimeRange(start: 10_000_000, end: 14_000_000)
        #expect(turns.places(of: second) == 1...2)
    }

    @Test func noMarksGiveNoRange() {
        let layout = TraceLanes.layout(events: [], mode: .duration)
        #expect(layout.timeRange(from: 0, to: 1) == nil)
        #expect(layout.axis.isEmpty)
    }

    @Test func aTurnIsATimeRange() {
        #expect(TraceLanes.turns(events: Self.run) == [1, 2])
        let first = TraceLanes.turnRange(events: Self.run, turn: 1)
        #expect(Self.seconds(first?.start) == 0 && Self.seconds(first?.end) == 8)
        #expect(TraceLanes.turnRange(events: Self.run, turn: 9) == nil)
    }

    @Test func theRangeIsWrittenInWords() {
        let range = TraceTimeRange(start: 14_400_000_000, end: 14_440_000_000)
        #expect(range.text(timeZone: TimeZone(identifier: "UTC")!) == "04:00:00 to 04:00:40 (40 s)")
        #expect(TraceTimeRange(start: 5, end: 1) == TraceTimeRange(start: 1, end: 5))
    }

    // MARK: Rows

    private func make(_ events: [Event]) async -> RunTimelineModel {
        let client = FakeEventsClient()
        client.add(events)
        let model = RunTimelineModel(
            client: client, runId: EventFixtures.runId.rawValue, runActive: true,
            timeZone: EventFixtures.utc, sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        await model.refresh()
        return model
    }

    @Test func theRowsFollowTheRange() async {
        let model = await make(Self.run + [Self.event(7, .net, seconds: 11, turn: 2)])
        #expect(model.rows.map(\.id) == [7, 5, 3, 1])
        model.timeRange = TraceTimeRange(start: 10_000_000, end: 14_000_000)
        #expect(model.rows.map(\.id) == [7, 5])
        #expect(model.hasFilter)
        // A tool call that runs into the range counts.
        model.timeRange = TraceTimeRange(start: 7_000_000, end: 9_000_000)
        #expect(model.rows.map(\.id) == [3])
        model.timeRange = nil
        #expect(model.rows.count == 4)
    }

    @Test func aToolRowShowsItsDuration() async {
        let model = await make(Self.run)
        let tool = model.rows.first { $0.kind == .tool }
        #expect(tool?.durationText == "3.0 s")
        #expect(tool?.startMicros == 5_000_000 && tool?.endMicros == 8_000_000)
        // A call the adapter timed shows that time; a running call and other rows show none.
        let timed = Self.event(
            9, .tool, seconds: 1, turn: 1, toolUseId: "t",
            ["phase": .string("call"), "durationMs": .int(250)])
        #expect(EventRows.timelineRow(timed).durationText == "250 ms")
        let running = Self.event(
            10, .tool, seconds: 1, turn: 1, toolUseId: "r", status: .running,
            ["phase": .string("call")])
        #expect(EventRows.timelineRow(running).durationText == nil)
        #expect(model.rows.first { $0.kind == .user }?.durationText == nil)
    }

    @Test func aCallWithItsOwnEndHasADuration() {
        let call = Self.event(
            1, .tool, seconds: 2, end: 4.5, turn: 1, toolUseId: "x", ["phase": .string("call")])
        #expect(EventRows.timelineRow(call).durationText == "2.5 s")
    }

    // MARK: Figures and the clock

    @Test func theFiguresOfTheWholeRun() {
        // Turn 1 runs 0 to 8 s, turn 2 runs 10 to 14 s; two model calls.
        let figures = TraceLanes.figures(events: Self.run)
        #expect(figures.duration == 14 && figures.turns == 2 && figures.calls == 2)
        #expect(figures.durationText == "14 s")
        #expect(TraceLanes.figures(events: []) == TraceFigures(duration: 0, turns: 0, calls: 0))
    }

    @Test func theFiguresOfASelectedRange() {
        let second = TraceTimeRange(start: 10_000_000, end: 14_000_000)
        let figures = TraceLanes.figures(events: Self.run, range: second)
        #expect(figures.duration == 4 && figures.turns == 1 && figures.calls == 1)
        let both = TraceLanes.figures(
            events: Self.run, range: TraceTimeRange(start: 0, end: 20_000_000))
        #expect(both.turns == 2 && both.calls == 2)
        // A span between the turns holds nothing.
        let gap = TraceLanes.figures(
            events: Self.run, range: TraceTimeRange(start: 8_500_000, end: 9_500_000))
        #expect(gap.turns == 0 && gap.calls == 0 && gap.duration == 1)
    }

    @Test func sideCallsAreNotCounted() {
        let side = Self.event(
            9, .context, seconds: 20, turn: 3, ["side": .int(1), "durationMs": .int(1000)])
        #expect(
            TraceLanes.figures(events: Self.run + [side]) == TraceLanes.figures(events: Self.run))
    }

    @Test func aToolThatRunsIntoTheRangeCountsItsTurn() {
        let range = TraceTimeRange(start: 7_000_000, end: 9_000_000)
        let figures = TraceLanes.figures(events: Self.run, range: range)
        #expect(figures.turns == 1 && figures.calls == 0)
    }

    @Test func theClockHasFourToSixLabelsAcrossTheAxis() {
        let utc = TimeZone(identifier: "UTC")!
        let layout = TraceLanes.layout(events: Self.run, mode: .duration)
        let ticks = TraceLanes.ticks(layout: layout, count: 5, timeZone: utc)
        #expect(ticks.count == 5)
        #expect(ticks.map(\.fraction) == [0, 0.25, 0.5, 0.75, 1])
        #expect(ticks.first?.label == "00:00:00" && ticks.last?.label == "00:00:14")
        #expect(ticks[2].label == "00:00:07")
        #expect(TraceLanes.ticks(layout: layout, count: 1).count == 4)
        #expect(TraceLanes.ticks(layout: layout, count: 99).count == 6)
        // The other views have a clock too; their labels still rise.
        for mode in [TraceViewMode.turns, .calls] {
            let labels = TraceLanes.ticks(
                layout: TraceLanes.layout(events: Self.run, mode: mode), timeZone: utc
            ).map(\.label)
            #expect(labels.count == 5 && labels == labels.sorted(), "\(mode)")
        }
        #expect(TraceLanes.ticks(layout: TraceLanes.layout(events: [], mode: .duration)).isEmpty)
    }
}
