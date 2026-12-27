import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct TraceViewTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    static func event(
        _ id: Int, _ kind: EventKind, seconds: Double, turn: Int = 1, toolUseId: String? = nil,
        status: EventStatus = .ok, summary: String = "s", _ attrs: [String: RecordJSON] = [:],
        blobs: [String: RecordJSON]? = nil
    ) -> Event {
        var all = attrs
        if kind != .net { all["turn"] = .int(Int64(turn)) }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(seconds * 1_000_000), kind: kind,
            source: .hostGateway, trust: .agent, toolUseId: toolUseId, summary: summary,
            status: status, attrs: .object(all), blobs: blobs.map { .object($0) })
    }

    /// Two turns with two hours of nothing between them.
    private static var idle: [Event] {
        [
            event(1, .user, seconds: 0),
            event(2, .context, seconds: 20, ["durationMs": .int(5000)]),
            event(3, .user, seconds: 7_200, turn: 2),
            event(4, .context, seconds: 7_230, turn: 2, ["durationMs": .int(5000)]),
        ]
    }

    // MARK: The default

    @Test func theLanesOpenOnTheFullAxisAndTurnsCutsTheIdleTime() {
        // The lanes open in Duration, the full axis; the Turns view cuts out the idle time.
        #expect(RunTraceModel.defaultMode == .duration)
        #expect(RunTraceModel().mode == .duration)
        #expect(TraceViewMode.duration.rawValue == "Duration")
        let turns = TraceLanes.layout(events: Self.idle, mode: .turns)
        let full = TraceLanes.layout(events: Self.idle, mode: .duration)
        #expect(turns.total == 2 && full.total == 7_230)
    }

    // MARK: Turn lines and breaks

    @Test func eachTurnStartsWithALine() {
        for mode in TraceViewMode.allCases {
            let layout = TraceLanes.layout(events: Self.idle, mode: mode)
            #expect(layout.turnLines.map(\.label) == ["Turn 1", "Turn 2"], "\(mode)")
            #expect(layout.turnLines[0].x == 0)
        }
        let turns = TraceLanes.layout(events: Self.idle, mode: .turns)
        #expect(turns.turnLines.map(\.x) == [0, 1])
    }

    @Test func aRunThatStartsWithOtherThingsGetsAStartLine() {
        let events =
            [
                Self.event(
                    1, .tool, seconds: 0, toolUseId: "a", status: .running,
                    ["phase": .string("call")])
            ]
            + [
                Self.event(2, .user, seconds: 50, turn: 2),
                Self.event(3, .context, seconds: 100, turn: 2),
            ]
        let layout = TraceLanes.layout(events: events, mode: .duration)
        #expect(layout.turnLines.first?.label == "Turn 1")
        let late = TraceLanes.layout(
            events: [
                Self.event(1, .user, seconds: 0, turn: 2),
                Self.event(2, .context, seconds: 100, turn: 3),
            ],
            mode: .duration)
        #expect(late.turnLines.map(\.label) == ["Turn 2", "Turn 3"])
    }

    @Test func aLongQuietGapIsABreakWithItsLength() {
        let layout = TraceLanes.layout(events: Self.idle, mode: .turns)
        #expect(layout.breaks.count == 1 && layout.breaks[0].x == 1)
        #expect(layout.breaks[0].label == "idle 1 h 59 min")
        #expect(layout.breaks[0].seconds == 7_180)
        // The full axis does not cut anything.
        #expect(TraceLanes.layout(events: Self.idle, mode: .duration).breaks.isEmpty)
    }

    @Test func aGapWithAnEventInItIsNotCut() {
        let host = Self.event(9, .net, seconds: 3_600)
        #expect(TraceLanes.layout(events: Self.idle + [host], mode: .turns).breaks.isEmpty)
    }

    @Test func aShortGapIsNotCut() {
        // 20 s is under 30 s; 100 s is over 30 s but under 5% of a 10,000 s run.
        let short = [
            Self.event(1, .user, seconds: 0), Self.event(2, .context, seconds: 10),
            Self.event(3, .user, seconds: 30, turn: 2),
            Self.event(4, .context, seconds: 40, turn: 2),
        ]
        #expect(TraceLanes.layout(events: short, mode: .turns).breaks.isEmpty)
        let share = [
            Self.event(1, .user, seconds: 0), Self.event(2, .context, seconds: 10),
            Self.event(3, .user, seconds: 110, turn: 2),
            Self.event(4, .context, seconds: 10_000, turn: 2),
        ]
        #expect(TraceLanes.layout(events: share, mode: .turns).breaks.isEmpty)
    }

    @Test func breakLabels() {
        #expect(TraceBreak(x: 0, start: 0, end: 45_000_000).label == "idle 45 s")
        #expect(TraceBreak(x: 0, start: 0, end: 135_000_000).label == "idle 2 min 15 s")
        #expect(TraceBreak(x: 0, start: 0, end: 8_040_000_000).label == "idle 2 h 14 min")
    }

    @Test func aSelectionAcrossABreakKeepsBothTurnsWhole() {
        let layout = TraceLanes.layout(events: Self.idle, mode: .turns)
        let both = layout.timeRange(from: 0, to: 2)
        #expect(both?.start == 0 && both?.end == 7_230_000_000)
        let second = layout.timeRange(from: 1, to: 2)
        #expect(second?.start == 7_200_000_000)
        let across = layout.timeRange(from: 0.5, to: 1.5)
        #expect(across?.start == 10_000_000 && across?.end == 7_215_000_000)
    }

    // MARK: The window

    @Test func clippingKeepsWhatIsInsideAndShiftsItToZero() {
        let layout = TraceLanes.layout(events: Self.idle, mode: .duration)
        let window = layout.clipped(to: 7_000...7_230)
        #expect(window.total == 230)
        #expect(window.marks.allSatisfy { $0.start >= 0 && $0.end <= 230 })
        #expect(window.marks.map(\.id).sorted() == [3, 4])
        #expect(window.time(at: 0, isStart: true) == 7_000_000_000)
        #expect(window.time(at: 230, isStart: false) == 7_230_000_000)
        #expect(window.turnLines.map(\.label) == ["Turn 2"] && window.turnLines[0].x == 200)
        // The whole range gives the layout itself.
        #expect(layout.clipped(to: 0...7_230) == layout)
    }

    private static func longRun() -> [Event] {
        // Four turns over 30 minutes, the last two over the last 12 minutes.
        var out: [Event] = []
        var id = 1
        for (turn, start) in [(1, 0.0), (2, 300.0), (3, 800.0), (4, 1_500.0)] {
            out.append(event(id, .user, seconds: start, turn: turn))
            out.append(
                event(id + 1, .context, seconds: start + 60, turn: turn, ["durationMs": .int(3000)])
            )
            id += 2
        }
        return out
    }

    @Test func aRunOpensWholeAndTheLatestIsAChoice() {
        let events = Self.longRun()
        let layout = TraceLanes.layout(events: events, mode: .duration)
        let model = RunTraceModel()
        #expect(model.viewState == .fit && model.window(layout: layout, events: events) == nil)
        model.latest()
        let range = model.visibleTimeRange(layout: layout, events: events)
        // The last two turns start at 800 s: longer than 10 minutes back from 1,560 s.
        #expect(range?.start == 800_000_000 && range?.end == 1_560_000_000)
        let window = model.window(layout: layout, events: events)
        #expect(
            abs((window?.lowerBound ?? 0) - 800) < 0.001
                && abs((window?.upperBound ?? 0) - 1_560) < 0.001)
        // A short run is shown whole.
        let short = Array(events.prefix(2))
        #expect(
            model.visibleTimeRange(
                layout: TraceLanes.layout(events: short, mode: .duration), events: short) == nil)
    }

    /// A click on a mark that stands for several shows the time they fill; when that is all the
    /// lanes show already, the caller opens the first of them.
    @Test func aNumberedMarkOpensItsPartOfTheAxis() {
        let events = Self.longRun()
        let layout = TraceLanes.layout(events: events, mode: .duration)
        let model = RunTraceModel()
        let range = TraceTimeRange(start: 800_000_000, end: 1_000_000_000)
        #expect(model.zoom(to: range, layout: layout, events: events))
        let window = model.window(layout: layout, events: events)
        #expect(abs((window?.lowerBound ?? 0) - 750) < 0.001)
        #expect(abs((window?.upperBound ?? 0) - 1_050) < 0.001)
        #expect(!model.zoom(to: range, layout: layout, events: events))
        let moment = TraceTimeRange(start: 800_000_000, end: 800_000_000)
        #expect(!model.zoom(to: moment, layout: layout, events: events))
        #expect(model.timeRange == nil)
    }

    @Test func zoomPanAndFitChangeOnlyTheView() {
        let events = Self.longRun()
        let layout = TraceLanes.layout(events: events, mode: .duration)
        let model = RunTraceModel()
        model.fit()
        #expect(model.window(layout: layout, events: events) == nil)
        model.zoom(by: 0.5, layout: layout, events: events)
        let zoomed = model.window(layout: layout, events: events)
        #expect(zoomed.map { $0.upperBound - $0.lowerBound } == 780)
        model.pan(by: -0.5, layout: layout, events: events)
        let panned = model.window(layout: layout, events: events)
        #expect(
            panned.map { $0.lowerBound } == 0
                || (panned?.lowerBound ?? 1) < (zoomed?.lowerBound ?? 0))
        model.zoom(by: 4, layout: layout, events: events)
        #expect(model.viewState == .fit)
        // Zooming in never goes below the narrowest window.
        for _ in 0..<30 { model.zoom(by: 0.5, layout: layout, events: events) }
        let narrow = model.window(layout: layout, events: events)
        #expect(
            (narrow?.upperBound ?? 0) - (narrow?.lowerBound ?? 0) >= 1_560
                * RunTraceModel.minimumSpan - 0.001)
        #expect(model.timeRange == nil)
    }

    @Test func theWindowFollowsThePresentUntilThePersonPansAway() {
        var events = Self.longRun()
        var layout = TraceLanes.layout(events: events, mode: .duration)
        let model = RunTraceModel()
        #expect(model.isFollowing)
        model.latest()
        // A zoom that keeps the right edge at the present stays pinned and moves on.
        model.zoom(by: 0.5, layout: layout, events: events)
        #expect(model.isFollowing)
        let before = model.visibleTimeRange(layout: layout, events: events)
        events.append(Self.event(20, .context, seconds: 1_800, turn: 4, ["durationMs": .int(1000)]))
        layout = TraceLanes.layout(events: events, mode: .duration)
        let after = model.visibleTimeRange(layout: layout, events: events)
        #expect(after?.end == 1_800_000_000 && (after?.end ?? 0) > (before?.end ?? 0))
        #expect(
            (after?.end ?? 0) - (after?.start ?? 0) == (before?.end ?? 0) - (before?.start ?? 0))
        // Panning to the past stops the following; "Latest" returns to it.
        model.pan(by: -0.5, layout: layout, events: events)
        #expect(!model.isFollowing)
        let held = model.visibleTimeRange(layout: layout, events: events)
        events.append(Self.event(21, .context, seconds: 1_900, turn: 4, ["durationMs": .int(1000)]))
        layout = TraceLanes.layout(events: events, mode: .duration)
        #expect(model.visibleTimeRange(layout: layout, events: events) == held)
        model.latest()
        #expect(model.isFollowing && model.viewState == .auto)
    }

    @Test func aSelectedRangeStopsFollowingAndLatestClearsIt() {
        let model = RunTraceModel()
        var seen: [TraceTimeRange?] = []
        model.observeRange { seen.append($0) }
        let range = TraceTimeRange(start: 1, end: 5)
        model.select(range)
        model.select(range)
        #expect(!model.isFollowing && seen == [range])
        model.latest()
        #expect(model.isFollowing && model.timeRange == nil && seen == [range, nil])
    }
}
