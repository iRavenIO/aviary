import AviaryKit
import Foundation
import Observation

/// What the Timeline tab of one run shows: the rows after the filters, and the count of events
/// that arrived while the person had scrolled up (spec 5.5). It holds no view code.
@MainActor @Observable
public final class RunTimelineModel {
    /// The rows that pass the filters, oldest first.
    public private(set) var rows: [TimelineRowText] = []
    /// Events that arrived after the person scrolled up and have not been seen.
    public private(set) var newEventCount = 0
    /// Whether the view is at the bottom, where a live run follows the newest event.
    public private(set) var isFollowing = true

    /// Only these kinds; empty for every kind.
    public var selectedKinds: Set<EventKind> = [] { didSet { refilter() } }
    public var errorsOnly = false { didSet { refilter() } }
    public var searchText = "" { didSet { refilter() } }

    /// Spec is silent: the kinds the type filter offers; the kinds wave 1 and wave 2 produce.
    public static let filterKinds: [EventKind] = [
        .lifecycle, .net, .dns, .blocked, .alert, .assistant, .tool, .user, .system, .context,
        .checkpoint, .apply, .gap,
    ]

    @ObservationIgnored private let feed: EventFeed
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var cache: [Int: TimelineRowText] = [:]
    @ObservationIgnored private var seenId = 0
    @ObservationIgnored private var runActive: Bool
    @ObservationIgnored private var shown = false

    /// - Parameters:
    ///   - runActive: whether the run is active, as the list knows it.
    ///   - sleep: the pause between polls; tests pass one that waits for the test.
    public init(
        client: any EventsClient, runId: String, runActive: Bool,
        timeZone: TimeZone = .current, maxKept: Int = EventFeed.maxKept,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.feed = EventFeed(client: client, runId: runId, maxKept: maxKept, sleep: sleep)
        self.runActive = runActive
        self.timeZone = timeZone
        feed.onChange = { [weak self] in self?.absorb() }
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
        !selectedKinds.isEmpty || errorsOnly
            || !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The tab is shown: load, and poll while the run is active.
    public func show() {
        shown = true
        feed.show(runActive: runActive)
    }

    /// The tab is hidden: stop polling.
    public func hide() {
        shown = false
        feed.hide()
    }

    /// The list says the run is now active or not. A shown tab restarts its timer.
    public func setRunActive(_ active: Bool) {
        guard active != runActive else { return }
        runActive = active
        if shown { feed.show(runActive: active) }
    }

    /// The view tells whether it is scrolled to the bottom. Arriving there clears the count.
    public func setFollowing(_ following: Bool) {
        isFollowing = following
        if following {
            seenId = rows.last?.id ?? seenId
            newEventCount = 0
        }
    }

    /// Spec is silent: waits for one load or poll; for tests and for a caller that must know.
    public func refresh() async { await feed.fetch() }

    /// Builds the rows of new and refreshed events once, and forgets the dropped ones.
    private func absorb() {
        let changes = feed.takeChanges()
        for id in changes.dropped { cache[id] = nil }
        for id in changes.changed {
            if let event = feed.event(id: id) {
                cache[id] = EventRows.timelineRow(event, timeZone: timeZone)
            }
        }
        refilter()
    }

    /// Applies the filters and the search to the cached rows. No row text is built here.
    private func refilter() {
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        var out: [TimelineRowText] = []
        out.reserveCapacity(feed.events.count)
        for event in feed.events {
            guard let row = cache[event.id] else { continue }
            if !selectedKinds.isEmpty && !selectedKinds.contains(row.kind) { continue }
            if errorsOnly && !row.isError { continue }
            if !needle.isEmpty
                && !EventRows.contains(needle, in: [row.summary, row.badgeWord, row.time])
            {
                continue
            }
            out.append(row)
        }
        rows = out
        if isFollowing {
            seenId = out.last?.id ?? seenId
            newEventCount = 0
        } else {
            var count = 0
            for row in out.reversed() {
                if row.id <= seenId { break }
                count += 1
            }
            newEventCount = count
        }
    }
}
