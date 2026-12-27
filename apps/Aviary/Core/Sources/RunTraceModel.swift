import AviaryKit
import Foundation
import Observation

/// How the lanes look at time. Zoom and pan change only this; they never filter rows.
public enum TraceViewState: Equatable, Sendable {
    /// "Follow the latest": when the run is long, the latest stretch; it follows the present.
    case auto
    /// The default: the whole run.
    case fit
    /// A window the person set. `pinned` means its right edge is the present, so it moves on as
    /// the run grows.
    case manual(range: TraceTimeRange, pinned: Bool)
}

/// What the pages of one run share: the selected range of time, the view of the lanes (mode, zoom
/// and pan). Tabs read the range from here, so one
/// selection limits the Timeline, the Network tab, the map and the Changes tab alike.
@MainActor @Observable
public final class RunTraceModel {
    /// The lanes open on the full time axis: that is the Duration view. The view "Turns" cuts out
    /// the idle time between turns.
    public static let defaultMode: TraceViewMode = .duration
    /// The window of the latest shows at least this long a stretch of a long run.
    public static let defaultWindowSeconds = 600.0
    /// ... or the last two turns, whichever is longer.
    public static let defaultWindowTurns = 2
    /// The narrowest window a zoom reaches, as a part of the whole axis.
    public static let minimumSpan = 0.01
    /// How much wider the window is than the marks it opens.
    static let roomAround = 1.5

    public var mode: TraceViewMode = RunTraceModel.defaultMode
    /// Only events that touch this span are shown by the tabs; nil for all.
    public private(set) var timeRange: TraceTimeRange?
    public private(set) var viewState: TraceViewState = .fit
    @ObservationIgnored private var observers: [(TraceTimeRange?) -> Void] = []

    public init() {}

    // MARK: The range

    /// Calls `observer` each time the range changes, so tab models can limit their rows.
    public func observeRange(_ observer: @escaping (TraceTimeRange?) -> Void) {
        observers.append(observer)
    }

    public func select(_ range: TraceTimeRange?) {
        guard range != timeRange else { return }
        timeRange = range
        for observer in observers { observer(range) }
    }

    public func clearRange() { select(nil) }

    // MARK: The window

    /// The span of time the lanes show, or nil for the whole run.
    public func visibleTimeRange(layout: TraceLayout, events: [Event]) -> TraceTimeRange? {
        guard let first = layout.axis.first?.time, let last = layout.axis.last?.time, last > first
        else { return nil }
        switch viewState {
        case .fit: return nil
        case .auto: return Self.defaultWindow(first: first, last: last, events: events)
        case .manual(let range, let pinned):
            guard pinned else { return range }
            let span = range.end - range.start
            return TraceTimeRange(start: max(first, last - span), end: last)
        }
    }

    /// The window of the latest in a long run: the longer of the last 10 minutes and the last two
    /// turns. Nil (show it all) when that reaches back to the start.
    public static func defaultWindow(
        first: EpochMicroseconds, last: EpochMicroseconds, events: [Event]
    ) -> TraceTimeRange? {
        let turns = TraceLanes.turns(events: events)
        var start = last - EpochMicroseconds(defaultWindowSeconds * 1_000_000)
        if turns.count >= defaultWindowTurns,
            let range = TraceLanes.turnRange(
                events: events, turn: turns[turns.count - defaultWindowTurns])
        {
            start = min(start, range.start)
        }
        return start <= first ? nil : TraceTimeRange(start: start, end: last)
    }

    /// The window as places on the axis of `layout`; nil for the whole axis.
    public func window(layout: TraceLayout, events: [Event]) -> ClosedRange<Double>? {
        visibleTimeRange(layout: layout, events: events).flatMap { layout.places(of: $0) }
    }

    /// Whether the window moves on with the present: no range is selected and the person has not
    /// panned away.
    public var isFollowing: Bool {
        if timeRange != nil { return false }
        if case .manual(_, let pinned) = viewState { return pinned }
        return true
    }

    // MARK: Zoom and pan

    /// Zooms around the middle of the window: a factor under 1 zooms in, over 1 out.
    public func zoom(by factor: Double, layout: TraceLayout, events: [Event]) {
        guard factor.isFinite, factor > 0, layout.total > 0 else { return }
        let current = window(layout: layout, events: events) ?? 0...layout.total
        let span = (current.upperBound - current.lowerBound) * factor
        let clamped = min(layout.total, max(layout.total * Self.minimumSpan, span))
        if clamped >= layout.total * 0.999 {
            viewState = .fit
            return
        }
        // A window that follows the present keeps the present at its right edge; any other
        // zooms around its middle.
        var following = false
        switch viewState {
        case .auto: following = true
        case .manual(_, let pinned): following = pinned
        case .fit: following = false
        }
        let low =
            following
            ? current.upperBound - clamped
            : (current.lowerBound + current.upperBound) / 2 - clamped / 2
        set(low: low, span: clamped, layout: layout)
    }

    /// Shows the part of the axis from `low` to `high` with a little room at each side. False when
    /// the lanes show no more than that already, so there is nothing to look into.
    public func zoom(to range: TraceTimeRange, layout: TraceLayout, events: [Event]) -> Bool {
        guard let places = layout.places(of: range), layout.total > 0 else { return false }
        let current = window(layout: layout, events: events) ?? 0...layout.total
        let length = places.upperBound - places.lowerBound
        guard length > 0 else { return false }
        let span = min(
            layout.total, max(layout.total * Self.minimumSpan, length * Self.roomAround))
        guard span < (current.upperBound - current.lowerBound) * 0.9 else { return false }
        set(low: places.lowerBound - (span - length) / 2, span: span, layout: layout)
        return true
    }

    /// Moves the window by a part of its width: negative to the past.
    public func pan(by fraction: Double, layout: TraceLayout, events: [Event]) {
        guard fraction.isFinite, let current = window(layout: layout, events: events) else {
            return
        }
        let span = current.upperBound - current.lowerBound
        set(low: current.lowerBound + fraction * span, span: span, layout: layout)
    }

    private func set(low: Double, span: Double, layout: TraceLayout) {
        let start = min(max(0, low), layout.total - span)
        let end = start + span
        guard let range = layout.timeRange(from: start, to: end) else { return }
        viewState = .manual(range: range, pinned: end >= layout.total - layout.total * 1e-6)
    }

    /// Shows the whole run.
    public func fit() { viewState = .fit }

    /// Back to following the present: the default window, and no selected range.
    public func latest() {
        viewState = .auto
        clearRange()
    }
}
