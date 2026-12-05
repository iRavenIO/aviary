import AviaryKit
import Foundation
import Observation

/// The chips over the host list of the Network page (premium plan, task C3).
public enum NetworkHostFilter: String, CaseIterable, Sendable, Identifiable {
    case all = "All"
    /// Hosts with at least one request that was let through.
    case allowed = "Allowed"
    /// Hosts with at least one blocked request.
    case blocked = "Blocked"

    public var id: String { rawValue }
}

/// One host of the Network page: the requests of all loaded runs to it.
public struct NetworkHostRow: Identifiable, Equatable, Sendable {
    /// The host name in lower case.
    public let id: String
    /// The host as the first request named it, as plain text.
    public let host: String
    /// The connections (`net` and `blocked` events) to the host.
    public let requests: Int
    public let blocked: Int
    /// The agents whose runs reached the host, by id, sorted.
    public let agentIds: [String]
    /// The start of the newest request, in microseconds.
    public let lastMicros: EpochMicroseconds
    /// "14:05:09" for a request of today, "3 Dec 14:05:09" for an older one.
    public let lastText: String
    /// The places of the map the host's addresses resolve to.
    public let places: Set<String>

    public var allowed: Int { requests - blocked }

    /// "12 requests".
    public var requestsText: String { requests == 1 ? "1 request" : "\(requests) requests" }
    /// "3 blocked", or nil when none was blocked.
    public var blockedText: String? { blocked > 0 ? "\(blocked) blocked" : nil }
}

/// The Network page over the network events of all runs (premium plan, task C3): the map and
/// the hosts, with the agent, project and time filters of the Activity page, a chip for
/// allowed or blocked, and a place picked on the map. The events come from an `ActivityModel`
/// with `networkOnly`; the hosts count only the events loaded so far. It holds no view code.
@MainActor @Observable
public final class AllNetworkModel: NetworkMapSource {
    /// The hosts that pass the chip and the place, newest request first.
    public private(set) var hosts: [NetworkHostRow] = []
    /// Every host of the loaded events, newest request first.
    public private(set) var allHosts: [NetworkHostRow] = []
    /// Where the loaded connections went; empty with no map data.
    public private(set) var map = NetworkMapSummary.empty

    public var hostFilter: NetworkHostFilter = .all { didSet { refilter() } }
    /// Only hosts of this place (a click on a dot of the map); nil for all.
    public var placeFilter: String? { didSet { refilter() } }
    /// The map data; nil draws no map. The page sets it from the app's bundle.
    public var geo: GeoData? { didSet { rebuild() } }

    /// The paged events of all runs, with their filters.
    public let events: ActivityModel
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timeZone: TimeZone

    /// - Parameters:
    ///   - client: the daemon's `allEvents`; nil when the app has no daemon to ask.
    ///   - geo: the map data; nil for no map.
    ///   - pageSize: events per page, 1 to `AllEventsRequest.maxLimit`.
    ///   - now: the clock for the time range and the row times. Tests pass a fixed one.
    ///   - timeZone: for "Today" and the row times.
    public init(
        client: (any AllEventsClient)?, geo: GeoData? = nil,
        pageSize: Int = AllEventsRequest.defaultLimit,
        now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current
    ) {
        self.events = ActivityModel(
            client: client, networkOnly: true, kinds: nil, pageSize: pageSize, now: now,
            timeZone: timeZone)
        self.geo = geo
        self.now = now
        self.timeZone = timeZone
    }

    /// Whether the map data is there, so the page can draw the map.
    public var hasMap: Bool { geo != nil }
    /// The map section's rows: the page's map is not live, so it sends no rings.
    public var mapRows: [NetworkRowText] { [] }

    public var agentFilter: String? { events.agentFilter }
    public var projectFilter: String? { events.projectFilter }
    public var timeRange: ActivityTimeRange { events.timeRange }
    public var agentChoices: [String] { events.agentChoices }
    public var projectChoices: [String] { events.projectChoices }
    public var isLoading: Bool { events.isLoading }
    public var isLoadingMore: Bool { events.isLoadingMore }
    public var errorText: String? { events.errorText }
    public var hasLoaded: Bool { events.hasLoaded }
    public var canLoadMore: Bool { events.canLoadMore }

    // MARK: Loading and filters

    public func refresh() async {
        await events.refresh()
        rebuild()
    }

    public func loadMore() async {
        await events.loadMore()
        rebuild()
    }

    public func setAgent(_ id: String?) async {
        await events.setAgent(id)
        rebuild()
    }

    public func setProject(_ id: String?) async {
        await events.setProject(id)
        rebuild()
    }

    public func setTimeRange(_ range: ActivityTimeRange) async {
        await events.setTimeRange(range)
        rebuild()
    }

    private func rebuild() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        allHosts = Self.hostRows(
            events.items, geo: geo, today: calendar.startOfDay(for: now()), calendar: calendar)
        if let geo {
            map = NetworkMapModel.summarize(events: events.items.map(\.event), geo: geo)
        } else {
            map = .empty
        }
        // A place that is no longer on the map would hide every host.
        if let place = placeFilter, !map.dots.contains(where: { $0.id == place }) {
            placeFilter = nil
        } else {
            refilter()
        }
    }

    private func refilter() {
        let dot = placeFilter.flatMap { id in map.dots.first { $0.id == id } }
        hosts = allHosts.filter { row in
            switch hostFilter {
            case .all: break
            case .allowed: if row.allowed == 0 { return false }
            case .blocked: if row.blocked == 0 { return false }
            }
            guard let place = placeFilter else { return true }
            return row.places.contains(place) || dot?.hostNames.contains(row.id) == true
        }
    }

    // MARK: Pure grouping

    /// The hosts of the events, newest request first (then by host). Each event is read as the
    /// run's Network tab reads it (`EventRows.networkRow`), so host and place agree with it.
    /// `dns` events are lookups, not requests, and add nothing; the map counts them the same
    /// way.
    // Spec is silent: an event with no host is grouped under its address, or "Unknown host".
    public static func hostRows(
        _ items: [AllEventsItem], geo: GeoData?, today: Date, calendar: Calendar
    ) -> [NetworkHostRow] {
        struct Sum {
            var host: String
            var requests = 0
            var blocked = 0
            var agents: Set<String> = []
            var last: EpochMicroseconds = .min
            var places: Set<String> = []
        }
        var sums: [String: Sum] = [:]
        for item in items where NetworkMapModel.isConnection(item.event) {
            let row = EventRows.networkRow(item.event, timeZone: calendar.timeZone, geo: geo)
            var host = row.host
            if host.isEmpty {
                host = EventRows.safe(
                    EventRows.textAttr(item.event, "address") ?? "", limit: EventRows.hostLimit)
            }
            if host.isEmpty { host = "Unknown host" }
            let key = host.lowercased()
            var sum = sums[key] ?? Sum(host: host)
            sum.requests += 1
            if row.isBlocked { sum.blocked += 1 }
            sum.agents.insert(item.agentId)
            sum.last = max(sum.last, item.event.ts)
            if let place = row.place { sum.places.insert(place) }
            sums[key] = sum
        }
        return sums.map { key, sum in
            NetworkHostRow(
                id: key, host: sum.host, requests: sum.requests, blocked: sum.blocked,
                agentIds: sum.agents.sorted(), lastMicros: sum.last,
                lastText: ActivityModel.timeText(sum.last, today: today, calendar: calendar),
                places: sum.places)
        }
        .sorted { ($0.lastMicros, $1.id) > ($1.lastMicros, $0.id) }
    }
}
