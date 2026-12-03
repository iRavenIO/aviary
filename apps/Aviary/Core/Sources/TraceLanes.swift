import AviaryKit
import Foundation

/// The three lanes over the Timeline (ruling E29).
public enum TraceLaneKind: String, CaseIterable, Sendable {
    case input = "Input"
    case model = "Model"
    case tools = "Tools"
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
}

public struct TraceLayout: Equatable, Sendable {
    public let marks: [TraceMark]
    /// The width of the whole x axis, in the units of the marks; never zero.
    public let total: Double

    public func marks(in lane: TraceLaneKind) -> [TraceMark] { marks.filter { $0.lane == lane } }
}

/// The geometry of the lanes as a pure function of a run's events (contract section 5): Input
/// marks are `user` events, Model spans come from `context` events (end = the event's time,
/// start = end minus `durationMs`), and Tools spans run from a call to its result.
public enum TraceLanes {
    private struct Span {
        let id: Int
        let lane: TraceLaneKind
        let start: Int64
        let end: Int64
        let failed: Bool
        let running: Bool
        let rowId: Int
        var turn: Int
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
                spans.append(
                    Span(
                        id: event.id, lane: .tools, start: event.ts, end: end,
                        failed: partner.map { EventRows.isError($0) } ?? EventRows.isError(event),
                        running: running, rowId: event.id, turn: carried))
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
                running: span.running, rowId: span.rowId)
        }
        var marks: [TraceMark] = []
        var total: Double
        switch mode {
        case .duration:
            for span in spans {
                marks.append(
                    make(span, Double(span.start - origin) / 1e6, Double(span.end - origin) / 1e6))
            }
            total = Double(latest - origin) / 1e6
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
        }
        return TraceLayout(marks: marks, total: total > 0 ? total : 1)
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
