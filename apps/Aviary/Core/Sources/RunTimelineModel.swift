import AviaryKit
import Foundation
import Observation

/// Which rows the Timeline shows by who wrote them: all, the agent's steps, or the host's traffic.
public enum TimelineScope: String, CaseIterable, Sendable, Identifiable {
    case all = "All"
    case agent = "Agent"
    case network = "Network"

    public var id: String { rawValue }
}

/// One line of the Timeline: a divider where the turn changes, or a row.
public enum TimelineItem: Identifiable, Equatable, Sendable {
    case divider(turn: Int)
    case row(TimelineRowText)

    public var id: String {
        switch self {
        case .divider(let turn): "turn-\(turn)"
        case .row(let row): TimelineItem.rowKey(row.id)
        }
    }

    /// The scroll id of the row of an event.
    public static func rowKey(_ eventId: Int) -> String { "event-\(eventId)" }
}

/// What the Timeline tab of one run shows: the rows after the filters, and the count of events
/// that arrived while the person had scrolled up (spec 5.5). It holds no view code.
@MainActor @Observable
public final class RunTimelineModel {
    /// The rows that pass the filters, newest first by time then id (ruling L13).
    public private(set) var rows: [TimelineRowText] = []
    /// The rows with a divider "Turn N" above the newest row of each turn, so each turn reads
    /// as one block in the newest-first order.
    public private(set) var items: [TimelineItem] = []
    /// The items the list draws: the newest `shownTurns` turn blocks (owner's request,
    /// 6 December 2026). A chosen span of time shows all of its items.
    public private(set) var shownItems: [TimelineItem] = []
    /// True when older turns are left below the shown ones.
    public private(set) var hasMoreTurns = false
    /// How many turn blocks the list shows; the end of the list adds the turn before.
    public private(set) var shownTurns = TurnPaging.firstPage
    /// Events that arrived after the person scrolled up and have not been seen.
    public private(set) var newEventCount = 0
    /// Whether the view is at the top, where a live run follows the newest event.
    public private(set) var isFollowing = true

    /// Only these kinds; empty for every kind.
    public var selectedKinds: Set<EventKind> = [] { didSet { refilter() } }
    public var errorsOnly = false { didSet { refilter() } }
    public var searchText = "" { didSet { refilter() } }
    public var scope: TimelineScope = .all { didSet { refilter() } }
    /// Side calls of the agent (a title, a summary, a check) are hidden unless this is on.
    public var showSideCalls = false { didSet { refilter() } }
    /// Only steps that touch this span of time; nil for all. The person sets it by dragging
    /// across the lanes or by choosing a turn.
    public var timeRange: TraceTimeRange? { didSet { refilter() } }

    /// Spec is silent: the kinds the type filter offers. A `context` event has no row.
    public static let filterKinds: [EventKind] = [
        .lifecycle, .net, .dns, .blocked, .alert, .assistant, .tool, .user, .system,
        .checkpoint, .apply, .gap, .advisor, .browser,
    ]

    private struct Cached {
        let event: Event
        let partner: Event?
        let active: Bool
        let row: TimelineRowText
    }

    @ObservationIgnored private let feed: EventFeed
    @ObservationIgnored private let ownsFeed: Bool
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var cache: [Int: Cached] = [:]
    @ObservationIgnored private var built: [TimelineRowText] = []
    @ObservationIgnored private var seenId = 0
    @ObservationIgnored private var runActive: Bool
    @ObservationIgnored private var shown = false

    /// A model that owns its feed.
    /// - Parameters:
    ///   - runActive: whether the run is active, as the list knows it.
    ///   - sleep: the pause between polls; tests pass one that waits for the test.
    public convenience init(
        client: any EventsClient, runId: String, runActive: Bool,
        timeZone: TimeZone = .current, maxKept: Int = EventFeed.maxKept,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.init(
            feed: EventFeed(client: client, runId: runId, maxKept: maxKept, sleep: sleep),
            owns: true, runActive: runActive, timeZone: timeZone)
    }

    /// A model over a feed that the page shares with the other models. The page starts and
    /// stops that feed; `show` and `hide` of this model leave it alone.
    public convenience init(
        sharing feed: EventFeed, runActive: Bool, timeZone: TimeZone = .current
    ) {
        self.init(feed: feed, owns: false, runActive: runActive, timeZone: timeZone)
        absorb()
    }

    private init(feed: EventFeed, owns: Bool, runActive: Bool, timeZone: TimeZone) {
        self.feed = feed
        self.ownsFeed = owns
        self.runActive = runActive
        self.timeZone = timeZone
        feed.addObserver { [weak self] in self?.absorb() }
    }

    public var runId: String { feed.runId }
    /// Whether the first load has finished.
    public var hasLoaded: Bool { feed.hasLoaded }
    public var errorText: String? { feed.errorText }
    /// How many events are held before the filters.
    public var totalCount: Int { feed.events.count }
    /// How many of the oldest events were dropped to keep the memory bounded.
    public var droppedCount: Int { feed.droppedCount }
    public var isPolling: Bool { feed.isPolling }
    public var hasFilter: Bool {
        !selectedKinds.isEmpty || errorsOnly || scope != .all || timeRange != nil
            || !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The tab is shown: load, and poll while the run is active.
    public func show() {
        shown = true
        if ownsFeed { feed.show(runActive: runActive) }
    }

    /// The tab is hidden: stop polling.
    public func hide() {
        shown = false
        if ownsFeed { feed.hide() }
    }

    /// The list says the run is now active or not. A shown tab restarts its timer.
    public func setRunActive(_ active: Bool) {
        guard active != runActive else { return }
        runActive = active
        if shown && ownsFeed { feed.show(runActive: active) }
        absorb()
    }

    /// The view tells whether it is scrolled to the top. Arriving there clears the count.
    public func setFollowing(_ following: Bool) {
        isFollowing = following
        if following {
            seenId = rows.map(\.id).max() ?? seenId
            newEventCount = 0
        }
    }

    /// Spec is silent: waits for one load or poll; for tests and for a caller that must know.
    public func refresh() async { await feed.fetch() }

    /// Builds the rows from the feed's events. A tool call and its result, which share a
    /// `toolUseId`, make one row at the place of the call; a `context` event makes none. A row
    /// is built again only when its event, or the result joined to it, changed.
    private func absorb() {
        let events = feed.events
        var results: [String: Event] = [:]
        var calls: Set<String> = []
        for event in events where event.kind == .tool {
            guard let key = event.toolUseId else { continue }
            if EventRows.isToolResult(event) { results[key] = event } else { calls.insert(key) }
        }
        // Only the newest notice of a changed Mac copy is a row; older ones are left out.
        var newestMacCopy: Int?
        for event in events where event.kind == .system && MacCopyChange(event: event) != nil {
            if newestMacCopy.map({ event.id > $0 }) ?? true { newestMacCopy = event.id }
        }
        var next: [Int: Cached] = [:]
        var out: [TimelineRowText] = []
        out.reserveCapacity(events.count)
        for event in events {
            if event.kind == .context { continue }
            if event.kind == .system, event.id != newestMacCopy,
                MacCopyChange(event: event) != nil
            {
                continue
            }
            var partner: Event?
            if event.kind == .tool, let key = event.toolUseId {
                if EventRows.isToolResult(event) {
                    if calls.contains(key) { continue }
                } else {
                    partner = results[key]
                }
            }
            if let hit = cache[event.id], hit.event == event, hit.partner == partner,
                hit.active == runActive
            {
                next[event.id] = hit
                out.append(hit.row)
            } else {
                let row = EventRows.timelineRow(
                    event, partner: partner, runActive: runActive, timeZone: timeZone)
                next[event.id] = Cached(event: event, partner: partner, active: runActive, row: row)
                out.append(row)
            }
        }
        cache = next
        built = out.sorted {
            EventRows.isNewer($0.startMicros, $0.id, than: $1.startMicros, $1.id)
        }
        refilter()
    }

    /// Shows one more turn block: the list reached its end.
    public func showOlderTurn() {
        guard hasMoreTurns else { return }
        shownTurns += 1
        page()
    }

    /// Shows the turn blocks down to the row of this event, so a scroll to it can land.
    public func reveal(rowId: Int) {
        let key = TimelineItem.rowKey(rowId)
        guard let index = items.firstIndex(where: { $0.id == key }) else { return }
        let above = items[..<index].reduce(0) { count, item in
            if case .divider = item { return count + 1 }
            return count
        }
        guard above > shownTurns else { return }
        shownTurns = above
        page()
    }

    /// Cuts the items after the newest `shownTurns` dividers.
    private func page() {
        guard timeRange == nil else {
            shownItems = items
            hasMoreTurns = false
            return
        }
        var dividers = 0
        for (index, item) in items.enumerated() {
            guard case .divider = item else { continue }
            dividers += 1
            if dividers > shownTurns {
                shownItems = Array(items[..<index])
                hasMoreTurns = true
                return
            }
        }
        shownItems = items
        hasMoreTurns = false
    }

    /// Applies the filters and the search to the built rows. No row text is built here.
    private func refilter() {
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        var kept: [TimelineRowText] = []
        var lines: [TimelineItem] = []
        var lastTurn: Int?
        var labelled: Set<Int> = []
        for row in built {
            if row.isSide && !showSideCalls { continue }
            switch scope {
            case .all: break
            case .agent: if !row.isAgentStep { continue }
            case .network: if !EventRows.networkKinds.contains(row.kind) { continue }
            }
            if !selectedKinds.isEmpty && !selectedKinds.contains(row.kind) { continue }
            if errorsOnly && !row.isError { continue }
            if let range = timeRange,
                !range.overlaps(from: row.startMicros, to: row.endMicros)
            {
                continue
            }
            if !needle.isEmpty
                && !EventRows.contains(needle, in: [row.summary, row.badgeWord, row.time])
            {
                continue
            }
            // Newest first: the divider stands above the newest row of a turn. A row that is
            // not an agent step (a network row) stays where its time puts it: one that falls
            // between two turns ends the newer turn's block, just above the older divider.
            // A turn gets one divider only, even if a row of it is sorted out of its block.
            if row.isAgentStep && !row.isSide, let turn = row.turn, turn != lastTurn {
                if labelled.insert(turn).inserted { lines.append(.divider(turn: turn)) }
                lastTurn = turn
            }
            lines.append(.row(row))
            kept.append(row)
        }
        rows = kept
        items = lines
        page()
        if isFollowing {
            seenId = kept.map(\.id).max() ?? seenId
            newEventCount = 0
        } else {
            newEventCount = EventRows.newCount(ids: kept.map(\.id), seenId: seenId)
        }
    }
}
