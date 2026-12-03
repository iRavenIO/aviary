import AviaryKit
import Foundation
import Observation

/// The chips over the Network table (spec 5.8).
public enum NetworkFilter: String, CaseIterable, Sendable, Identifiable {
    case all = "All"
    case inspected = "Inspected"
    case metadataOnly = "Metadata only"
    case blocked = "Blocked"

    public var id: String { rawValue }
}

/// What the Network tab of one run shows: rows from the events of kinds `net`, `dns` and
/// `blocked` (ruling E1), and the counts of the coverage strip. It holds no view code.
@MainActor @Observable
public final class RunNetworkModel {
    /// The rows that pass the chip and the search, oldest first.
    public private(set) var rows: [NetworkRowText] = []
    public private(set) var coverage = NetworkCoverage()
    /// Events that arrived after the person scrolled up and have not been seen.
    public private(set) var newEventCount = 0
    public private(set) var isFollowing = true

    public var filter: NetworkFilter = .all { didSet { refilter() } }
    public var searchText = "" { didSet { refilter() } }

    /// Spec is silent: the coverage counts are read on every fourth poll (about every 2 s).
    public static let coverageEvery = 4

    @ObservationIgnored private let feed: EventFeed
    @ObservationIgnored private let client: any EventsClient
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var cache: [Int: NetworkRowText] = [:]
    @ObservationIgnored private var seenId = 0
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var runActive: Bool
    @ObservationIgnored private var shown = false

    public init(
        client: any EventsClient, runId: String, runActive: Bool,
        timeZone: TimeZone = .current, maxKept: Int = EventFeed.maxKept,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.client = client
        self.feed = EventFeed(
            client: client, runId: runId, kinds: [.net, .dns, .blocked], maxKept: maxKept,
            sleep: sleep)
        self.runActive = runActive
        self.timeZone = timeZone
        feed.onChange = { [weak self] in self?.absorb() }
        feed.onTick = { [weak self] final in await self?.tick(final: final) }
    }

    public var runId: String { feed.runId }
    public var hasLoaded: Bool { feed.hasLoaded }
    public var errorText: String? { feed.errorText }
    public var totalCount: Int { feed.events.count }
    /// How many of the oldest events were dropped to keep the memory bounded.
    public var droppedCount: Int { feed.droppedCount }
    public var isPolling: Bool { feed.isPolling }

    public func show() {
        shown = true
        feed.show(runActive: runActive)
    }

    public func hide() {
        shown = false
        feed.hide()
    }

    public func setRunActive(_ active: Bool) {
        guard active != runActive else { return }
        runActive = active
        if shown { feed.show(runActive: active) }
    }

    public func setFollowing(_ following: Bool) {
        isFollowing = following
        if following {
            seenId = rows.last?.id ?? seenId
            newEventCount = 0
        }
    }

    /// One load or poll and the coverage, for tests and for a caller that must know.
    public func refresh() async {
        await feed.fetch()
        await loadCoverage()
    }

    /// Reads the coverage on every fourth tick, and always on the last one of a cycle, so the
    /// strip agrees with the table once the run has ended.
    private func tick(final: Bool) async {
        defer { ticks += 1 }
        if final || ticks % Self.coverageEvery == 0 { await loadCoverage() }
    }

    private func loadCoverage() async {
        if let fresh = try? await client.networkCoverage(runId: feed.runId), fresh != coverage {
            coverage = fresh
        }
    }

    private func absorb() {
        let changes = feed.takeChanges()
        for id in changes.dropped { cache[id] = nil }
        for id in changes.changed {
            if let event = feed.event(id: id) {
                cache[id] = EventRows.networkRow(event, timeZone: timeZone)
            }
        }
        refilter()
    }

    private func refilter() {
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        var out: [NetworkRowText] = []
        out.reserveCapacity(feed.events.count)
        for event in feed.events {
            guard let row = cache[event.id] else { continue }
            switch filter {
            case .all: break
            case .inspected: if !row.isInspected { continue }
            case .metadataOnly: if !row.isMetadataOnly { continue }
            case .blocked: if !row.isBlocked { continue }
            }
            if !needle.isEmpty
                && !EventRows.contains(
                    needle,
                    in: [
                        row.host, row.path, row.method, row.status, row.rule, row.reason,
                        row.proto,
                    ])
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
