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
    /// The rows that pass the chip and the search, newest first by time then id (ruling L13).
    public private(set) var rows: [NetworkRowText] = []
    /// The rows the list draws: the newest `shownTurns` turns of `rows` (owner's request,
    /// 6 December 2026). A chosen span of time shows all of its rows.
    public private(set) var shownRows: [NetworkRowText] = []
    /// The rows that open a turn's block, with the turn's number.
    public private(set) var turnDividers: [Int: Int] = [:]
    /// True when older turns are left below the shown rows.
    public private(set) var hasMoreTurns = false
    /// How many turns the list shows; the end of the list adds the turn before.
    public private(set) var shownTurns = TurnPaging.firstPage
    public private(set) var coverage = NetworkCoverage()
    /// Where the connections of the run went, by country; empty with no map data.
    public private(set) var map = NetworkMapSummary.empty
    /// Events that arrived after the person scrolled up and have not been seen.
    public private(set) var newEventCount = 0
    public private(set) var isFollowing = true

    public var filter: NetworkFilter = .all { didSet { refilter() } }
    public var searchText = "" { didSet { refilter() } }
    /// Only rows of this place (a click on a dot of the map): a country code or a city's id; nil
    /// for all.
    public var placeFilter: String? { didSet { refilter() } }
    /// Only connections that began in this span; nil for all. It limits the rows and the map.
    public var timeRange: TraceTimeRange? {
        didSet {
            rebuildMap()
            refilter()
        }
    }

    /// The table row under the pointer (its id); the map then shows only its places.
    public var hoveredRow: Int?
    /// The places (dot codes) of the rows that pass every filter but the place: the dots the map
    /// shows with no row hovered.
    public private(set) var listedPlaces: Set<String> = []

    /// The host names (lower case) of the place picked on the map, for marking their events in
    /// the lanes.
    public var selectedPlaceHosts: Set<String> {
        placeFilter.flatMap { id in map.dots.first { $0.id == id }?.hostNames } ?? []
    }

    /// Spec is silent: the coverage counts are read on every fourth poll (about every 2 s).
    public static let coverageEvery = 4

    private struct Cached {
        let event: Event
        let row: NetworkRowText
    }

    @ObservationIgnored private let feed: EventFeed
    @ObservationIgnored private let ownsFeed: Bool
    @ObservationIgnored private let client: any EventsClient
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private let geo: GeoData?
    @ObservationIgnored private var cache: [Int: Cached] = [:]
    @ObservationIgnored private var built: [NetworkRowText] = []
    @ObservationIgnored private var seenId = 0
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var runActive: Bool
    @ObservationIgnored private var shown = false

    /// A model that owns its feed.
    public convenience init(
        client: any EventsClient, runId: String, runActive: Bool,
        timeZone: TimeZone = .current, maxKept: Int = EventFeed.maxKept, geo: GeoData? = nil,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.init(
            client: client,
            feed: EventFeed(
                client: client, runId: runId, kinds: [.net, .dns, .blocked], maxKept: maxKept,
                sleep: sleep),
            owns: true, runActive: runActive, timeZone: timeZone, geo: geo)
    }

    /// A model over a feed that the page shares with the other models; it takes the kinds
    /// `net`, `dns` and `blocked` out of it. The page starts and stops that feed.
    public convenience init(
        client: any EventsClient, sharing feed: EventFeed, runActive: Bool,
        timeZone: TimeZone = .current, geo: GeoData? = nil
    ) {
        self.init(
            client: client, feed: feed, owns: false, runActive: runActive, timeZone: timeZone,
            geo: geo)
        absorb()
    }

    private init(
        client: any EventsClient, feed: EventFeed, owns: Bool, runActive: Bool, timeZone: TimeZone,
        geo: GeoData?
    ) {
        self.geo = geo
        self.client = client
        self.feed = feed
        self.ownsFeed = owns
        self.runActive = runActive
        self.timeZone = timeZone
        feed.addObserver { [weak self] in self?.absorb() }
        feed.addTickHandler { [weak self] final in await self?.tick(final: final) }
    }

    /// Whether the map data is there, so the tab can draw the map.
    public var hasMap: Bool { geo != nil }

    public var runId: String { feed.runId }
    public var hasLoaded: Bool { feed.hasLoaded }
    public var errorText: String? { feed.errorText }
    public var totalCount: Int {
        feed.events.lazy.filter { EventRows.networkKinds.contains($0.kind) }.count
    }
    /// How many of the oldest events were dropped to keep the memory bounded.
    public var droppedCount: Int { feed.droppedCount }
    public var isPolling: Bool { feed.isPolling }

    public func show() {
        shown = true
        if ownsFeed {
            feed.show(runActive: runActive)
        } else {
            Task { await loadCoverage() }
        }
    }

    public func hide() {
        shown = false
        if ownsFeed { feed.hide() }
    }

    public func setRunActive(_ active: Bool) {
        guard active != runActive else { return }
        runActive = active
        if shown && ownsFeed { feed.show(runActive: active) }
    }

    public func setFollowing(_ following: Bool) {
        isFollowing = following
        if following {
            seenId = rows.map(\.id).max() ?? seenId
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
        // A shared feed also polls while the Timeline is shown; the coverage is read only for
        // a shown Network tab.
        guard ownsFeed || shown else { return }
        if final || ticks % Self.coverageEvery == 0 { await loadCoverage() }
    }

    private func loadCoverage() async {
        if let fresh = try? await client.networkCoverage(runId: feed.runId), fresh != coverage {
            let hadDestinations = coverage.destinations != nil
            coverage = fresh
            if fresh.destinations != nil || hadDestinations {
                rebuildMap()
                refilter()
            }
        }
    }

    private func absorb() {
        var next: [Int: Cached] = [:]
        var out: [NetworkRowText] = []
        for event in feed.events where EventRows.networkKinds.contains(event.kind) {
            if let hit = cache[event.id], hit.event == event {
                next[event.id] = hit
                out.append(hit.row)
            } else {
                let row = EventRows.networkRow(event, timeZone: timeZone, geo: geo)
                next[event.id] = Cached(event: event, row: row)
                out.append(row)
            }
        }
        cache = next
        built = out.sorted {
            EventRows.isNewer($0.startMicros, $0.id, than: $1.startMicros, $1.id)
        }
        // With the daemon's destinations the map does not change as events come in.
        if coverage.destinations == nil { rebuildMap() }
        refilter()
    }

    /// Feeds the map from the daemon's destinations (the addresses really dialled) when it gave
    /// them, and only otherwise from the events: their addresses can be the gateway's DNS pool.
    private func rebuildMap() {
        guard let geo else { return }
        let all = feed.events.filter { EventRows.networkKinds.contains($0.kind) }
        if let range = timeRange {
            let inRange = all.filter {
                range.overlaps(from: $0.ts, to: max($0.ts, $0.endTs ?? $0.ts))
            }
            if let destinations = coverage.destinations {
                map =
                    NetworkMapModel.summarize(
                        connections: NetworkMapModel.connections(
                            from: inRange, joinedTo: destinations),
                        geo: geo
                    ).joined
            } else {
                map = NetworkMapModel.summarize(events: inRange, geo: geo)
            }
            return
        }
        if let destinations = coverage.destinations {
            map = NetworkMapModel.summarize(
                connections: NetworkMapModel.connections(from: destinations), geo: geo)
        } else {
            map = NetworkMapModel.summarize(
                events: feed.events.filter { EventRows.networkKinds.contains($0.kind) }, geo: geo)
        }
    }

    /// The places (dot codes) of a row, by the rule of `matches`: with the daemon's destinations
    /// the dots that hold its host name, otherwise its own place when the map has it.
    public func places(of row: NetworkRowText) -> Set<String> {
        if coverage.destinations != nil {
            let host = row.host.lowercased()
            return Set(map.dots.filter { $0.hostNames.contains(host) }.map(\.code))
        }
        guard let place = row.place, map.dots.contains(where: { $0.code == place }) else {
            return []
        }
        return [place]
    }

    /// Whether a row belongs to the place a person picked. With the daemon's destinations the rows
    /// hold no real address, so the place's host names decide; otherwise the row's own place.
    private func matches(_ row: NetworkRowText, place: String) -> Bool {
        guard coverage.destinations != nil else { return row.place == place }
        // With a range the map is built from the events joined by host name, as the rows are.
        guard let dot = map.dots.first(where: { $0.id == place }) else { return false }
        return dot.hostNames.contains(row.host.lowercased())
    }

    /// Shows one more turn: the list reached its end.
    public func showOlderTurn() {
        guard hasMoreTurns else { return }
        shownTurns += 1
        page()
    }

    /// Cuts the rows after the newest `shownTurns` turns and marks where each turn starts.
    private func page() {
        let paging = TurnPaging(events: feed.events)
        let ids = rows.map(\.id)
        turnDividers = paging.dividers(ids: ids)
        guard timeRange == nil else {
            shownRows = rows
            hasMoreTurns = false
            return
        }
        let cut = paging.cut(ids: ids, shown: shownTurns)
        shownRows = Array(rows.prefix(cut.count))
        hasMoreTurns = cut.hasMore
    }

    private func refilter() {
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        var out: [NetworkRowText] = []
        var listed = Set<String>()
        for row in built {
            switch filter {
            case .all: break
            case .inspected: if !row.isInspected { continue }
            case .metadataOnly: if !row.isMetadataOnly { continue }
            case .blocked: if !row.isBlocked { continue }
            }
            if let range = timeRange,
                !range.overlaps(from: row.startMicros, to: row.startMicros)
            {
                continue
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
            // A picked place keeps the other dots, so another can be picked.
            listed.formUnion(places(of: row))
            if let place = placeFilter, !matches(row, place: place) { continue }
            out.append(row)
        }
        rows = out
        page()
        if listed != listedPlaces { listedPlaces = listed }
        if isFollowing {
            seenId = out.map(\.id).max() ?? seenId
            newEventCount = 0
        } else {
            newEventCount = EventRows.newCount(ids: out.map(\.id), seenId: seenId)
        }
    }
}

extension RunNetworkModel: NetworkMapSource {
    public var mapRows: [NetworkRowText] { rows }

    /// The dots of every listed row, or only those of the hovered row.
    public var shownMap: NetworkMapSummary {
        if let hoveredRow, let row = built.first(where: { $0.id == hoveredRow }) {
            return map.keeping(places(of: row))
        }
        return map.keeping(listedPlaces)
    }
}
