import AviaryKit
import Foundation

/// The lanes over the Timeline (`advisor`).
public enum TraceLaneKind: String, CaseIterable, Sendable {
    case input = "Input"
    case model = "Model"
    case tools = "Tools"
    /// One mark per tool call that writes a file.
    case files = "Files"
    /// The marks of `files` whose path is the agent's memory.
    case memory = "Memory"
    /// One mark per step of a suggestion (`advisor` events).
    case advisor = "Advisor"
    /// One mark per step of the agent browser (`browser` events).
    case browser = "Browser"

    /// Whether the lane is drawn when it has no marks.
    public var alwaysShown: Bool { self == .files || self == .memory }
}

/// How the x axis of the lanes is laid out.
public enum TraceViewMode: String, CaseIterable, Sendable, Identifiable {
    /// x is time.
    case duration = "Duration"
    /// Each turn gets the same width.
    case turns = "Turns"
    /// Each model call gets the same width.
    case calls = "Calls"

    public var id: String { rawValue }
}

/// One mark on a lane. `start` and `end` are in the units of `TraceLayout.total`: seconds for the
/// Duration view, turns for the Turns view, model calls for the Calls view.
public struct TraceMark: Identifiable, Equatable, Sendable {
    /// The id of the event the mark comes from.
    public let id: Int
    public let lane: TraceLaneKind
    public let start: Double
    public let end: Double
    /// A tool call whose result is an error.
    public let failed: Bool
    /// A tool call that has no result yet.
    public let running: Bool
    /// The event whose row a click on the mark scrolls to.
    public let rowId: Int
    /// What happened to the file; set on the Files and Memory lanes only.
    public var op: FileOp? = nil
}

/// One point of the axis: the place `x` (in the units of the marks) is the time `time`.
public struct TraceAxisPoint: Equatable, Sendable {
    public let x: Double
    public let time: EpochMicroseconds
}

/// A span of time, for the selection over the lanes. Both ends count.
public struct TraceTimeRange: Hashable, Sendable {
    public let start: EpochMicroseconds
    public let end: EpochMicroseconds

    public init(start: EpochMicroseconds, end: EpochMicroseconds) {
        self.start = min(start, end)
        self.end = max(start, end)
    }

    /// Whether the span `[from, to]` touches the range.
    public func overlaps(from: EpochMicroseconds, to: EpochMicroseconds) -> Bool {
        to >= start && from <= end
    }

    public var length: TimeInterval { Double(end - start) / 1e6 }

    /// "10:51:40 to 10:52:20 (40 s)".
    public func text(timeZone: TimeZone = .current) -> String {
        "\(EventRows.time(start, timeZone: timeZone)) to \(EventRows.time(end, timeZone: timeZone))"
            + " (\(SessionText.duration(length)))"
    }
}

/// A thin line across the lanes where a turn starts.
public struct TraceTurnLine: Equatable, Sendable {
    /// "Start" or "Turn 3".
    public let label: String
    public let x: Double
}

/// A stretch of idle time between two turns that the Turns view leaves out: no event of any
/// kind happened in it, and it is long.
public struct TraceBreak: Equatable, Sendable {
    /// Where the turns meet.
    public let x: Double
    public let start: EpochMicroseconds
    public let end: EpochMicroseconds

    public var seconds: TimeInterval { Double(end - start) / 1e6 }

    /// "idle 2 h 14 min", "idle 45 s".
    public var label: String {
        "idle " + SessionText.duration(seconds)
    }
}

public struct TraceLayout: Equatable, Sendable {
    public let marks: [TraceMark]
    public let turnLines: [TraceTurnLine]
    public let breaks: [TraceBreak]
    /// The width of the whole x axis, in the units of the marks; never zero.
    public let total: Double
    /// How x maps to time: piecewise linear, in the order of x. Empty when there are no marks.
    public let axis: [TraceAxisPoint]

    init(
        marks: [TraceMark], total: Double, axis: [TraceAxisPoint] = [],
        turnLines: [TraceTurnLine] = [], breaks: [TraceBreak] = []
    ) {
        self.turnLines = turnLines
        self.breaks = breaks
        self.marks = marks
        self.total = total
        self.axis = axis
    }

    public func marks(in lane: TraceLaneKind) -> [TraceMark] { marks.filter { $0.lane == lane } }

    /// The layout as seen through a window of the axis (zoom and pan): only what falls inside is
    /// kept, moved so the window starts at 0 and clipped at its edges. The window is not a
    /// filter of events: the rows below are not touched.
    public func clipped(to window: ClosedRange<Double>) -> TraceLayout {
        let low = max(0, window.lowerBound)
        let high = min(total, window.upperBound)
        guard high > low, !(low == 0 && high >= total) else { return self }
        let shifted: [TraceMark] = marks.compactMap { mark in
            guard mark.end >= low, mark.start <= high else { return nil }
            return TraceMark(
                id: mark.id, lane: mark.lane, start: max(mark.start, low) - low,
                end: min(mark.end, high) - low, failed: mark.failed, running: mark.running,
                rowId: mark.rowId, op: mark.op)
        }
        var newAxis: [TraceAxisPoint] = []
        for piece in pieces where piece.b.x > low && piece.a.x < high {
            func time(_ x: Double) -> EpochMicroseconds {
                let part = (x - piece.a.x) / (piece.b.x - piece.a.x)
                return piece.a.time + EpochMicroseconds(Double(piece.b.time - piece.a.time) * part)
            }
            let x0 = max(piece.a.x, low)
            let x1 = min(piece.b.x, high)
            newAxis.append(TraceAxisPoint(x: x0 - low, time: time(x0)))
            newAxis.append(TraceAxisPoint(x: x1 - low, time: time(x1)))
        }
        return TraceLayout(
            marks: shifted, total: high - low, axis: newAxis,
            turnLines: turnLines.filter { $0.x >= low && $0.x <= high }.map {
                TraceTurnLine(label: $0.label, x: $0.x - low)
            },
            breaks: breaks.filter { $0.x >= low && $0.x <= high }.map {
                TraceBreak(x: $0.x - low, start: $0.start, end: $0.end)
            })
    }

    /// The places of the given times, for marking events (such as the connections of one place)
    /// across the lanes.
    public func places(ofTimes times: [EpochMicroseconds]) -> [Double] {
        times.compactMap { x(at: $0, isStart: true) }.filter { $0 >= 0 && $0 <= total }
    }

    /// The pieces of the axis that have a width.
    private var pieces: [(a: TraceAxisPoint, b: TraceAxisPoint)] {
        zip(axis, axis.dropFirst()).filter { $0.0.x < $0.1.x }.map { ($0.0, $0.1) }
    }

    /// The time at place `x`. At a seam between two pieces (such as two turns) a start takes the
    /// later piece and an end the earlier one, so a drag across whole turns keeps them whole.
    public func time(at x: Double, isStart: Bool) -> EpochMicroseconds? {
        let all = pieces
        guard let first = all.first, let last = all.last else { return axis.first?.time }
        if x <= first.a.x { return first.a.time }
        if x >= last.b.x { return last.b.time }
        let hits = all.filter { $0.a.x <= x && x <= $0.b.x }
        guard let piece = isStart ? hits.last : hits.first else { return nil }
        let part = (x - piece.a.x) / (piece.b.x - piece.a.x)
        return piece.a.time + EpochMicroseconds(Double(piece.b.time - piece.a.time) * part)
    }

    /// The place of a time. A time in a gap between pieces goes to the next piece for a start
    /// and to the previous one for an end.
    public func x(at time: EpochMicroseconds, isStart: Bool) -> Double? {
        let all = pieces
        guard let first = all.first, let last = all.last else { return axis.first?.x }
        if time <= first.a.time { return first.a.x }
        if time >= last.b.time { return last.b.x }
        for (index, piece) in all.enumerated() {
            if time >= piece.a.time && time <= piece.b.time {
                guard piece.b.time > piece.a.time else { return isStart ? piece.a.x : piece.b.x }
                let part = Double(time - piece.a.time) / Double(piece.b.time - piece.a.time)
                return piece.a.x + (piece.b.x - piece.a.x) * part
            }
            if index + 1 < all.count, time > piece.b.time, time < all[index + 1].a.time {
                return isStart ? all[index + 1].a.x : piece.b.x
            }
        }
        return nil
    }

    /// The time range of a drag from place `a` to place `b`, in either direction.
    public func timeRange(from a: Double, to b: Double) -> TraceTimeRange? {
        let low = min(a, b)
        let high = max(a, b)
        guard let start = time(at: low, isStart: true), let end = time(at: high, isStart: false)
        else { return nil }
        return TraceTimeRange(start: start, end: end)
    }

    /// The places of a time range, for drawing it.
    public func places(of range: TraceTimeRange) -> ClosedRange<Double>? {
        guard let a = x(at: range.start, isStart: true), let b = x(at: range.end, isStart: false)
        else { return nil }
        return min(a, b)...max(a, b)
    }
}

/// The three figures over the lanes: how long, how many turns, how many model calls.
public struct TraceFigures: Equatable, Sendable {
    public let duration: TimeInterval
    public let turns: Int
    public let calls: Int
    /// Whether the figures are of a selected range, not of the whole run.
    public var isSelection = false

    /// Not "Duration": that is the run's time from start to end, which is longer.
    public var durationTitle: String { isSelection ? "Selected" : "First to last step" }
    public var durationText: String { SessionText.duration(duration) }
}

/// A clock label under the lanes, at `fraction` (0 to 1) of the axis.
public struct TraceTick: Equatable, Sendable {
    public let fraction: Double
    public let label: String
}

/// The geometry of the lanes as a pure function of a run's events (contract section 5): Input
/// marks are `user` events, Model spans come from `context` events (end = the event's time,
/// start = end minus `durationMs`), and Tools spans run from a call to its result.
public enum TraceLanes {
    /// An idle stretch is cut out of the Turns view when it is longer than this many seconds ...
    public static let idleSeconds = 30.0
    /// ... and longer than this share of the run.
    public static let idleShare = 0.05

    private struct Span {
        let id: Int
        let lane: TraceLaneKind
        let start: Int64
        let end: Int64
        let failed: Bool
        let running: Bool
        let rowId: Int
        var turn: Int
        var op: FileOp? = nil
    }

    /// - Parameters:
    ///   - now: the time a running call ends at; the newest event's time when nil.
    ///   - includeSide: whether the steps of side calls count; off by default, as in the rows.
    public static func layout(
        events: [Event], mode: TraceViewMode, now: EpochMicroseconds? = nil,
        includeSide: Bool = false
    ) -> TraceLayout {
        let newest = now ?? events.map { $0.endTs ?? $0.ts }.max() ?? 0
        var results: [String: Event] = [:]
        for event in events where EventRows.isToolResult(event) {
            if let key = event.toolUseId { results[key] = event }
        }
        let used = events.filter { includeSide || !SessionUse.isSide($0) }
        let contexts = used.filter { $0.kind == .context }.sorted { $0.ts < $1.ts }

        let writeById = Dictionary(
            FileWrites.calls(from: used).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        var spans: [Span] = []
        var carried = 1
        for event in used.sorted(by: { $0.id < $1.id }) {
            if let turn = EventRows.intAttr(event, TraceKeys.turn), turn > 0 { carried = turn }
            switch event.kind {
            case .user:
                spans.append(
                    Span(
                        id: event.id, lane: .input, start: event.ts, end: event.ts, failed: false,
                        running: false, rowId: event.id, turn: carried))
            case .context:
                let millis = Int64(EventRows.intAttr(event, TraceKeys.durationMs) ?? 0)
                let (length, overflow) = max(0, millis).multipliedReportingOverflow(by: 1000)
                let start = overflow ? 0 : max(0, event.ts - length)
                spans.append(
                    Span(
                        id: event.id, lane: .model, start: start, end: event.ts, failed: false,
                        running: false, rowId: answerRow(for: event, in: used), turn: carried))
            case .tool:
                if EventRows.isToolResult(event) { continue }
                let partner = event.toolUseId.flatMap { results[$0] }
                let ended = partner.map { max($0.ts, event.ts) }
                let running = partner == nil && event.status == .running
                let end = ended ?? (running ? max(newest, event.ts) : (event.endTs ?? event.ts))
                let failed = partner.map { EventRows.isError($0) } ?? EventRows.isError(event)
                spans.append(
                    Span(
                        id: event.id, lane: .tools, start: event.ts, end: end, failed: failed,
                        running: running, rowId: event.id, turn: carried))
                if let write = writeById[event.id] {
                    for lane in write.isMemory ? [TraceLaneKind.files, .memory] : [.files] {
                        spans.append(
                            Span(
                                id: event.id, lane: lane, start: event.ts, end: end, failed: failed,
                                running: running, rowId: event.id, turn: carried, op: write.op))
                    }
                }
            case .file where event.source == .hostShare:
                guard let activity = FileWrites.ops(from: [event]).first else { continue }
                for lane in activity.isMemory ? [TraceLaneKind.files, .memory] : [.files] {
                    spans.append(
                        Span(
                            id: event.id, lane: lane, start: event.ts, end: event.ts, failed: false,
                            running: false, rowId: event.id, turn: carried, op: activity.op))
                }
            case .advisor:
                // Only a well-formed step of the host gets a mark (`AdvisorStep(event:)`).
                guard AdvisorStep(event: event) != nil else { continue }
                spans.append(
                    Span(
                        id: event.id, lane: .advisor, start: event.ts, end: event.ts, failed: false,
                        running: false, rowId: event.id, turn: carried))
            case .browser:
                // Only a well-formed step of the host gets a mark (`BrowserStep(event:)`).
                guard BrowserStep(event: event) != nil else { continue }
                spans.append(
                    Span(
                        id: event.id, lane: .browser, start: event.ts, end: event.ts, failed: false,
                        running: false, rowId: event.id, turn: carried))
            default: continue
            }
        }
        guard let origin = spans.map(\.start).min() else {
            return TraceLayout(marks: [], total: 1)
        }
        let latest = spans.map(\.end).max() ?? origin

        func make(_ span: Span, _ x0: Double, _ x1: Double) -> TraceMark {
            TraceMark(
                id: span.id, lane: span.lane, start: x0, end: max(x0, x1), failed: span.failed,
                running: span.running, rowId: span.rowId, op: span.op)
        }
        var marks: [TraceMark] = []
        var total: Double
        var axis: [TraceAxisPoint] = []
        var breaks: [TraceBreak] = []
        switch mode {
        case .duration:
            for span in spans {
                marks.append(
                    make(span, Double(span.start - origin) / 1e6, Double(span.end - origin) / 1e6))
            }
            total = Double(latest - origin) / 1e6
            axis = [
                TraceAxisPoint(x: 0, time: origin),
                TraceAxisPoint(x: max(total, 1e-6), time: latest),
            ]
        case .turns:
            let turns = Array(Set(spans.map(\.turn))).sorted()
            var bounds: [Int: (lo: Int64, hi: Int64)] = [:]
            for span in spans {
                let old = bounds[span.turn] ?? (span.start, span.end)
                bounds[span.turn] = (min(old.lo, span.start), max(old.hi, span.end))
            }
            for span in spans {
                let index = Double(turns.firstIndex(of: span.turn) ?? 0)
                let range = bounds[span.turn] ?? (span.start, span.end)
                marks.append(
                    make(
                        span, index + fraction(span.start, range.lo, range.hi),
                        index + fraction(span.end, range.lo, range.hi)))
            }
            total = Double(turns.count)
            for (index, turn) in turns.enumerated() {
                let range = bounds[turn] ?? (origin, latest)
                axis.append(TraceAxisPoint(x: Double(index), time: range.lo))
                axis.append(TraceAxisPoint(x: Double(index + 1), time: range.hi))
                // The Turns view leaves the time between two turns out; when that time is long
                // and nothing at all happened in it, it gets a break mark with its length.
                if index + 1 < turns.count, let next = bounds[turns[index + 1]] {
                    let gap = next.lo - range.hi
                    let quiet = !events.contains { e in
                        let end = max(e.ts, e.endTs ?? e.ts)
                        return end > range.hi && e.ts < next.lo
                    }
                    if Double(gap) > idleSeconds * 1_000_000,
                        Double(gap) > idleShare * Double(latest - origin),
                        quiet
                    {
                        breaks.append(
                            TraceBreak(x: Double(index + 1), start: range.hi, end: next.lo))
                    }
                }
            }
        case .calls:
            let times = contexts.map(\.ts)
            func slot(_ t: Int64) -> Double {
                let index = times.filter { $0 < t }.count
                let lo = index == 0 ? origin : times[index - 1]
                let hi = index < times.count ? times[index] : max(latest, lo)
                return Double(index) + fraction(t, lo, hi)
            }
            var callIndex = 0
            for span in spans {
                if span.lane == .model {
                    marks.append(make(span, Double(callIndex), Double(callIndex + 1)))
                    callIndex += 1
                } else {
                    marks.append(make(span, slot(span.start), slot(span.end)))
                }
            }
            total = max(Double(times.count), marks.map(\.end).max() ?? 0)
            for index in 0..<max(1, Int(total.rounded(.up))) {
                let lo = index == 0 ? origin : times[min(index - 1, times.count - 1)]
                let hi = index < times.count ? times[index] : max(latest, lo)
                axis.append(TraceAxisPoint(x: Double(index), time: lo))
                axis.append(TraceAxisPoint(x: Double(index + 1), time: hi))
            }
        }
        // A thin line where each turn starts: the left edge of its first mark. "Start" marks the
        // beginning of the run when something other than a turn comes first.
        var firsts: [Int: Double] = [:]
        for (span, mark) in zip(spans, marks) {
            firsts[span.turn] = min(firsts[span.turn] ?? .infinity, mark.start)
        }
        var lines = firsts.sorted { $0.key < $1.key }.map {
            TraceTurnLine(label: "Turn \($0.key)", x: $0.value)
        }
        if let first = lines.first, first.x > 0.01 * max(total, 1e-9) {
            lines.insert(TraceTurnLine(label: "Start", x: 0), at: 0)
        }
        return TraceLayout(
            marks: marks, total: total > 0 ? total : 1, axis: axis, turnLines: lines,
            breaks: breaks)
    }

    /// Duration, turns and calls of the whole run, or of `range` when one is selected. Side calls
    /// do not count. A step is in the range when its time touches it; a model call when its end
    /// time is inside.
    public static func figures(events: [Event], range: TraceTimeRange? = nil) -> TraceFigures {
        let steps = events.filter {
            EventRows.agentKinds.contains($0.kind) && !SessionUse.isSide($0)
        }
        var results: [String: Event] = [:]
        for event in steps where EventRows.isToolResult(event) {
            if let key = event.toolUseId { results[key] = event }
        }
        func end(_ event: Event) -> EpochMicroseconds {
            max(event.ts, event.toolUseId.flatMap { results[$0]?.ts } ?? event.endTs ?? event.ts)
        }
        let inRange = steps.filter { event in
            range.map { $0.overlaps(from: event.ts, to: end(event)) } ?? true
        }
        let duration: TimeInterval
        if let range {
            duration = range.length
        } else if let first = steps.map(\.ts).min(), let last = steps.map(end).max() {
            duration = Double(last - first) / 1e6
        } else {
            duration = 0
        }
        let turns = Set(
            inRange.compactMap { EventRows.intAttr($0, TraceKeys.turn) }.filter { $0 > 0 })
        let calls = inRange.filter { event in
            event.kind == .context
                && (range.map { $0.start <= event.ts && event.ts <= $0.end } ?? true)
        }
        return TraceFigures(
            duration: duration, turns: turns.count, calls: calls.count, isSelection: range != nil)
    }

    /// Clock labels along the axis: `count` of them (4 to 6), the first at the start and the last
    /// at the end.
    public static func ticks(
        layout: TraceLayout, count: Int = 5, timeZone: TimeZone = .current
    ) -> [TraceTick] {
        guard !layout.axis.isEmpty else { return [] }
        let n = min(6, max(4, count))
        return (0..<n).compactMap { i in
            let fraction = Double(i) / Double(n - 1)
            guard let time = layout.time(at: layout.total * fraction, isStart: i < n - 1)
            else { return nil }
            return TraceTick(fraction: fraction, label: EventRows.time(time, timeZone: timeZone))
        }
    }

    /// The times of the connection events (`net`, `dns`, `blocked`) whose host is one of `hosts`
    /// (lower case), for marking a place's events across the lanes.
    public static func hostEventTimes(
        events: [Event], hosts: Set<String>
    ) -> [EpochMicroseconds] {
        guard !hosts.isEmpty else { return [] }
        return events.compactMap { event in
            guard EventRows.networkKinds.contains(event.kind),
                let host = EventRows.textAttr(event, "host"),
                hosts.contains(EventRows.safe(host, limit: EventRows.hostLimit).lowercased())
            else { return nil }
            return event.ts
        }
    }

    /// The turns the steps belong to, oldest first. Side calls do not count.
    public static func turns(events: [Event]) -> [Int] {
        let numbers = events.filter { !SessionUse.isSide($0) }.compactMap {
            EventRows.intAttr($0, TraceKeys.turn)
        }
        return Array(Set(numbers.filter { $0 > 0 })).sorted()
    }

    /// The time a turn took: from its first step to the end of its last one.
    public static func turnRange(events: [Event], turn: Int) -> TraceTimeRange? {
        let mine = events.filter {
            !SessionUse.isSide($0) && EventRows.intAttr($0, TraceKeys.turn) == turn
        }
        guard let start = mine.map(\.ts).min(), let end = mine.map({ $0.endTs ?? $0.ts }).max()
        else { return nil }
        return TraceTimeRange(start: start, end: end)
    }

    /// The part of `[lo, hi]` that `t` is at, from 0 to 1; 0 for an empty range.
    private static func fraction(_ t: Int64, _ lo: Int64, _ hi: Int64) -> Double {
        guard hi > lo else { return 0 }
        return min(1, max(0, Double(t - lo) / Double(hi - lo)))
    }

    /// The newest answer of the model before a `context` event and after the one before it; a
    /// click on the model mark scrolls to it. Falls back to the event itself.
    private static func answerRow(for context: Event, in events: [Event]) -> Int {
        let previous =
            events.filter { $0.kind == .context && $0.id < context.id }.map(\.id).max() ?? 0
        let answer =
            events.filter { $0.kind == .assistant && $0.id < context.id && $0.id > previous }
            .map(\.id).max()
        return answer ?? context.id
    }
}
