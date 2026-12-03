import AviaryKit
import Foundation
import Observation

/// The events of one run, loaded and kept current for one tab (M5 plan rulings E1, E2, E6).
/// The first load takes the newest 2,000 events. While the tab is shown and the run is active the
/// feed asks again every 500 ms with `afterId`; for a run that has ended it asks once. Events
/// merge by id, and the ids of rows that are still `running` go along to be refreshed.
@MainActor @Observable
public final class EventFeed {
    public static let firstLoadTail = EventsRequest.maxTail
    public static let pollInterval: TimeInterval = 0.5
    /// Spec is silent: how many events one model keeps in memory; the oldest drop first.
    public static let maxKept = 10_000
    /// Spec is silent: how many pages in a row one poll may read while the daemon says more wait.
    private static let maxPagesPerPoll = 20

    public private(set) var events: [Event] = []
    public private(set) var runState: RunState?
    public private(set) var hasLoaded = false
    public private(set) var errorText: String?
    /// How many of the oldest events were dropped because of `maxKept`.
    public private(set) var droppedCount = 0

    @ObservationIgnored public let runId: String
    @ObservationIgnored private let client: any EventsClient
    @ObservationIgnored private let kinds: [EventKind]?
    @ObservationIgnored private let interval: TimeInterval
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async -> Void
    @ObservationIgnored private var lastId = 0
    @ObservationIgnored private var index: [Int: Int] = [:]
    @ObservationIgnored private let maxKept: Int
    @ObservationIgnored private var runningSet: Set<Int> = []
    @ObservationIgnored private var changedIds: Set<Int> = []
    @ObservationIgnored private var droppedIds: [Int] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Called after the events changed.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Called after each load or poll, for work that rides on the same timer. The argument is
    /// true on the last call of a cycle: the run has ended, or it was ended when shown.
    @ObservationIgnored var onTick: ((Bool) async -> Void)?

    /// - Parameters:
    ///   - kinds: the kinds to ask for; nil for all.
    ///   - sleep: the pause between polls; tests pass one that waits for the test.
    public init(
        client: any EventsClient, runId: String, kinds: [EventKind]? = nil,
        interval: TimeInterval = EventFeed.pollInterval, maxKept: Int = EventFeed.maxKept,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.client = client
        self.runId = runId
        self.kinds = kinds
        self.interval = interval
        self.maxKept = maxKept
        self.sleep = sleep
    }

    public static let realSleep: @Sendable (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    /// Whether a timer is running.
    public var isPolling: Bool { task != nil }

    /// The tab is shown. `runActive` is the run's state as the list knows it.
    public func show(runActive: Bool) {
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            await self.cycle(runActive: runActive)
            if !Task.isCancelled { self.task = nil }
        }
    }

    /// The tab is hidden: stop the timer. The events stay.
    public func hide() {
        task?.cancel()
        task = nil
    }

    private var runEnded: Bool {
        runState.map { !Formatting.isActive($0) } ?? false
    }

    private func cycle(runActive: Bool) async {
        await fetch()
        var final = !runActive || runEnded
        await onTick?(final)
        guard !final else { return }
        while !Task.isCancelled {
            await sleep(interval)
            if Task.isCancelled { return }
            await fetch()
            final = runEnded
            await onTick?(final)
            if final { return }
        }
    }

    /// The ids that changed since the last call (new or refreshed events), and the ids that were
    /// dropped. A model uses them to rebuild only those rows.
    func takeChanges() -> (changed: Set<Int>, dropped: [Int]) {
        defer {
            changedIds = []
            droppedIds = []
        }
        return (changedIds, droppedIds)
    }

    /// The kept event with this id.
    func event(id: Int) -> Event? { index[id].map { events[$0] } }

    /// One load (the first time) or one poll, following `hasMore` for a few pages.
    public func fetch() async {
        var pages = 0
        while pages < Self.maxPagesPerPoll {
            pages += 1
            let request: EventsRequest
            if hasLoaded {
                request = EventsRequest(
                    runId: runId, afterId: lastId, limit: EventsRequest.maxLimit, kinds: kinds,
                    refreshIds: runningIds())
            } else {
                request = EventsRequest(
                    runId: runId, afterId: 0, limit: EventsRequest.maxLimit, kinds: kinds,
                    tail: Self.firstLoadTail)
            }
            let page: EventsPage
            do {
                page = try await client.events(request)
            } catch {
                if !Task.isCancelled { errorText = Self.describe(error) }
                return
            }
            if Task.isCancelled { return }
            let first = !hasLoaded
            errorText = nil
            hasLoaded = true
            apply(page)
            if first || !page.hasMore { return }
        }
    }

    private static func describe(_ error: Error) -> String {
        if let e = error as? AviaryError { return e.message }
        return "The events could not be read."
    }

    private func runningIds() -> [Int] {
        Array(runningSet.sorted().prefix(EventsRequest.maxRefreshIds))
    }

    private func apply(_ page: EventsPage) {
        var changed = runState != page.state
        runState = page.state
        for event in page.events {
            if let at = index[event.id] {
                events[at] = event
            } else if let last = events.last, event.id < last.id {
                let at = events.firstIndex { $0.id > event.id } ?? events.count
                events.insert(event, at: at)
                reindex()
            } else {
                index[event.id] = events.count
                events.append(event)
            }
            note(event)
            changed = true
        }
        for event in page.refreshed {
            if let at = index[event.id], events[at] != event {
                events[at] = event
                note(event)
                changed = true
            }
        }
        lastId = max(lastId, page.lastId)
        if events.count > maxKept {
            let extra = events.count - maxKept
            for dropped in events.prefix(extra) {
                droppedIds.append(dropped.id)
                changedIds.remove(dropped.id)
                runningSet.remove(dropped.id)
            }
            events.removeFirst(extra)
            droppedCount += extra
            reindex()
        }
        if changed { onChange?() }
    }

    private func note(_ event: Event) {
        changedIds.insert(event.id)
        if event.status == .running {
            runningSet.insert(event.id)
        } else {
            runningSet.remove(event.id)
        }
    }

    private func reindex() {
        index.removeAll(keepingCapacity: true)
        for (at, event) in events.enumerated() { index[event.id] = at }
    }
}
