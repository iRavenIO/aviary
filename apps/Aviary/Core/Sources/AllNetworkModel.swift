import AviaryKit
import Foundation
import Observation

/// The chips over the host list of the Network page.
public enum NetworkHostFilter: String, CaseIterable, Sendable, Identifiable {
    case all = "All"
    /// Hosts with at least one request that was let through.
    case allowed = "Allowed"
    /// Hosts with at least one blocked request.
    case blocked = "Blocked"

    public var id: String { rawValue }
}

/// The host rows of the Network page. Tests use a fake.
public protocol NetworkHostsClient: Sendable {
    func networkHosts(_ request: NetworkHostsRequest) async throws -> NetworkHostsPage
}

/// One host of the Network page: what all requests of the runs in the filters add up to, as
/// the daemon counts them.
public struct NetworkHostRow: Identifiable, Equatable, Sendable {
    /// The host name in lower case.
    public let id: String
    /// The host as the requests named it, as plain text.
    public let host: String
    public let runs: Int
    /// The requests (`net` and `blocked` events) to the host.
    public let requests: Int
    public let blocked: Int
    public let bytesUp: Int64
    public let bytesDown: Int64
    /// The start of the oldest and the newest request, in microseconds.
    public let firstMicros: EpochMicroseconds
    public let lastMicros: EpochMicroseconds
    /// "14:05:09" for a request of today, "3 Dec 14:05:09" for an older one.
    public let lastText: String
    /// The request counts of the mini timeline, oldest first, over the page's window.
    public let buckets: [Int]
    /// The public addresses the host's connections reached.
    public let addresses: [String]
    /// The places of the map the addresses resolve to.
    public let places: Set<String>

    public var allowed: Int { requests - blocked }

    /// "12 requests".
    public var requestsText: String { requests == 1 ? "1 request" : "\(requests) requests" }
    /// "3 blocked", or nil when none was blocked.
    public var blockedText: String? { blocked > 0 ? "\(blocked) blocked" : nil }
    /// "2 runs".
    public var runsText: String { runs == 1 ? "1 run" : "\(runs) runs" }
    /// "1.2 MB down, 300 B up".
    public var bytesText: String {
        "\(SessionText.bytes(bytesDown)) down, \(SessionText.bytes(bytesUp)) up"
    }
    /// "Last seen 14:05:09".
    public var lastSeenText: String { "Last seen \(lastText)" }
}

/// The Network page over the requests of all runs: the
/// map and the hosts, with the agent, project and time filters of the Activity page, a chip for
/// allowed or blocked, and a place picked on the map. The daemon groups the requests by host
/// and sends 20 hosts a page, newest first; more come on scroll. The map shows the places of
/// the loaded hosts. The agent and project choices come from a short page of the events of all
/// runs. It holds no view code.
@MainActor @Observable
public final class AllNetworkModel: NetworkMapSource {
    /// The most hosts kept, so a long scroll cannot grow without end.
    public static let maxKept = 2000
    /// Events asked for to fill the agent and project choices.
    public static let choicePageSize = 50

    /// The hosts that pass the chip and the place, newest request first.
    public private(set) var hosts: [NetworkHostRow] = []
    /// Every loaded host, newest request first.
    public private(set) var allHosts: [NetworkHostRow] = []
    /// Where the loaded hosts' connections went; empty with no map data.
    public private(set) var map = NetworkMapSummary.empty
    /// The blocked requests that were refused before any connection, so have no place.
    public private(set) var unplacedBlocked = 0
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var hostsError: String?
    public private(set) var hostsLoaded = false

    public var hostFilter: NetworkHostFilter = .all { didSet { rebuild() } }
    /// Only hosts of this place (a click on a dot of the map); nil for all.
    public var placeFilter: String? { didSet { refilter() } }
    /// The map data; nil draws no map. The page sets it from the app's bundle.
    public var geo: GeoData? { didSet { rebuild() } }
    /// The host row under the pointer (its id); the map then shows only its places.
    public var hoveredHost: String?

    /// The filters and the choices of agent and project.
    public let events: ActivityModel
    @ObservationIgnored private let eventsClient: (any AllEventsClient)?
    @ObservationIgnored private let hostsClient: (any NetworkHostsClient)?
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var summaries: [NetworkHostSummary] = []

    /// - Parameters:
    ///   - client: the daemon's `allEvents` and `networkHosts`; nil when the app has no daemon.
    ///     A client without `networkHosts` gives no host rows.
    ///   - geo: the map data; nil for no map.
    ///   - pageSize: hosts per page, 1 to `NetworkHostsRequest.maxLimit`.
    ///   - now: the clock for the time range and the row times. Tests pass a fixed one.
    ///   - timeZone: for "Today" and the row times.
    public init(
        client: (any AllEventsClient)?, geo: GeoData? = nil,
        pageSize: Int = NetworkHostsRequest.defaultLimit,
        now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current
    ) {
        self.events = ActivityModel(
            client: client, networkOnly: true, kinds: nil, pageSize: Self.choicePageSize,
            now: now, timeZone: timeZone)
        self.eventsClient = client
        self.hostsClient = client as? any NetworkHostsClient
        self.pageSize = min(max(1, pageSize), NetworkHostsRequest.maxLimit)
        self.geo = geo
        self.now = now
        self.timeZone = timeZone
    }

    /// Whether the map data is there, so the page can draw the map.
    public var hasMap: Bool { geo != nil }
    /// The page's map is not live, so it sends no rings from rows.
    public var mapRows: [NetworkRowText] { [] }

    /// The places of the hovered host; empty when none is hovered.
    public var hoveredPlaces: Set<String> {
        guard let hoveredHost else { return [] }
        return allHosts.first { $0.id == hoveredHost }?.places ?? []
    }

    /// The map follows the rows that pass the chip, so it shows the dots of every listed host
    /// (a picked place keeps the others, to pick another). A hovered host shows only its own.
    public var shownMap: NetworkMapSummary {
        guard let hoveredHost, let row = allHosts.first(where: { $0.id == hoveredHost }) else {
            return map
        }
        return map.keeping(row.places)
    }

    /// The line under the map about blocked requests with no place; nil when there is none.
    public var unplacedBlockedText: String? {
        Self.unplacedText(unplacedBlocked)
    }

    public static func unplacedText(_ count: Int) -> String? {
        switch count {
        case ..<1: return nil
        case 1: return "1 blocked request has no place: it was refused before any connection."
        default:
            return
                "\(count) blocked requests have no place: they were refused before any connection."
        }
    }

    public var agentFilter: String? { events.agentFilter }
    public var projectFilter: String? { events.projectFilter }
    public var timeRange: ActivityTimeRange { events.timeRange }
    public var agentChoices: [String] { events.agentChoices }
    public var projectChoices: [String] { events.projectChoices }
    public var errorText: String? { hostsError ?? events.errorText }
    public var hasLoaded: Bool { hostsLoaded }
    public var canLoadMore: Bool { cursor != nil && summaries.count < Self.maxKept }

    // MARK: Loading and filters

    /// The request of the current filters for the hosts.
    public func request(cursor: String? = nil) -> NetworkHostsRequest {
        NetworkHostsRequest(
            from: timeRange.from(now: now(), calendar: calendar), agentId: agentFilter,
            projectId: projectFilter, limit: pageSize, cursor: cursor)
    }

    /// The model of the detail sheet of one host, with the page's filters.
    public func requestsModel(for row: NetworkHostRow) -> HostRequestsModel {
        let kinds: [EventKind]? =
            switch hostFilter {
            case .all: nil
            case .allowed: [.net]
            case .blocked: [.blocked]
            }
        let sheet = HostRequestsModel(
            client: eventsClient, host: row.host,
            from: timeRange.from(now: now(), calendar: calendar),
            agentId: agentFilter, projectId: projectFilter, kinds: kinds, geo: geo, now: now,
            timeZone: timeZone)
        sheet.placeFilter = placeFilter
        return sheet
    }

    public func refresh() async {
        await events.refresh()
        await loadFirstPage()
    }

    /// The next 20 hosts. When the daemon refuses the cursor (for example after it restarted),
    /// the list starts again from the first page.
    public func loadMore() async {
        guard let hostsClient, let cursor, canLoadMore, !isLoading, !isLoadingMore else { return }
        let mine = generation
        isLoadingMore = true
        do {
            let page = try await hostsClient.networkHosts(request(cursor: cursor))
            guard mine == generation else { return }
            absorb(page)
            hostsError = nil
            isLoadingMore = false
        } catch {
            guard mine == generation else { return }
            isLoadingMore = false
            if (error as? AviaryError)?.code == .invalidState {
                await loadFirstPage()
            } else {
                hostsError = AppModel.describe(error)
            }
        }
    }

    public func setAgent(_ id: String?) async {
        guard id != agentFilter else { return }
        await events.setAgent(id)
        await loadFirstPage()
    }

    public func setProject(_ id: String?) async {
        guard id != projectFilter else { return }
        await events.setProject(id)
        await loadFirstPage()
    }

    public func setTimeRange(_ range: ActivityTimeRange) async {
        guard range != timeRange else { return }
        await events.setTimeRange(range)
        await loadFirstPage()
    }

    private func loadFirstPage() async {
        generation += 1
        let mine = generation
        guard let hostsClient else {
            hostsLoaded = true
            return
        }
        isLoading = true
        isLoadingMore = false
        do {
            let page = try await hostsClient.networkHosts(request())
            guard mine == generation else { return }
            summaries = []
            cursor = nil
            unplacedBlocked = page.unplacedBlocked ?? 0
            absorb(page)
            hostsError = nil
        } catch {
            guard mine == generation else { return }
            summaries = []
            cursor = nil
            unplacedBlocked = 0
            rebuild()
            hostsError = AppModel.describe(error)
        }
        hostsLoaded = true
        isLoading = false
    }

    private func absorb(_ page: NetworkHostsPage) {
        cursor = page.nextCursor
        var seen = Set(summaries.map { $0.host.lowercased() })
        for row in page.rows where summaries.count < Self.maxKept {
            guard seen.insert(row.host.lowercased()).inserted else { continue }
            summaries.append(row)
        }
        rebuild()
    }

    private func rebuild() {
        let calendar = calendar
        let today = calendar.startOfDay(for: now())
        allHosts = summaries.map {
            Self.row($0, geo: geo, today: today, calendar: calendar)
        }
        if let geo {
            // The map follows the loaded rows that pass the chip.
            let shown = summaries.filter { summary in
                passesChip(blocked: summary.blocked, requests: summary.requests)
            }
            map = NetworkMapModel.summarize(
                connections: NetworkMapModel.connections(fromHosts: shown), geo: geo)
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

    private func passesChip(blocked: Int, requests: Int) -> Bool {
        switch hostFilter {
        case .all: return true
        case .allowed: return requests - blocked > 0
        case .blocked: return blocked > 0
        }
    }

    private func refilter() {
        hosts = allHosts.filter { row in
            guard passesChip(blocked: row.blocked, requests: row.requests) else { return false }
            guard let place = placeFilter else { return true }
            return row.places.contains(place)
        }
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    // MARK: Pure text

    /// The row of one host the daemon counted. The host is made safe to show; an empty one
    /// reads "Unknown host".
    public static func row(
        _ summary: NetworkHostSummary, geo: GeoData?, today: Date, calendar: Calendar
    ) -> NetworkHostRow {
        var host = EventRows.safe(summary.host, limit: EventRows.hostLimit)
        if host.isEmpty { host = "Unknown host" }
        var places = Set<String>()
        if let geo {
            for address in summary.addresses {
                if let place = geo.resolve(address: address) { places.insert(place.id) }
            }
        }
        return NetworkHostRow(
            id: summary.host.lowercased(), host: host, runs: summary.runs,
            requests: summary.requests, blocked: summary.blocked, bytesUp: summary.bytesUp,
            bytesDown: summary.bytesDown, firstMicros: summary.firstTs,
            lastMicros: summary.lastTs,
            lastText: ActivityModel.timeText(summary.lastTs, today: today, calendar: calendar),
            buckets: summary.buckets, addresses: summary.addresses, places: places)
    }
}
