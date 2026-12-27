import AviaryKit
import Foundation
import Observation

/// The detail sheet of one host of the Network page: every request to
/// the host in the page's filters, newest first, 50 a page with more on scroll, through the
/// `host` filter of `allEvents`. The map shows the places of the loaded requests; a hovered
/// request shows only its own. It holds no view code.
@MainActor @Observable
public final class HostRequestsModel: NetworkMapSource {
    public static let pageSize = 50
    /// The most requests kept, so a long scroll cannot grow without end.
    public static let maxKept = 5000

    public let host: String
    /// The requests, newest first, as Timeline rows.
    public private(set) var rows: [ActivityRow] = []
    /// The events of `rows`, in the same order.
    public private(set) var items: [AllEventsItem] = []
    public private(set) var map = NetworkMapSummary.empty
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "HostRequestsModel") }
    }
    public private(set) var hasLoaded = false
    /// A click on a dot of the sheet's map: only requests of that place.
    public var placeFilter: String?
    /// The request under the pointer (an `ActivityRow` id); the map then shows only its place.
    public var hoveredId: String?
    /// The request whose detail is open (an `ActivityRow` id); nil for none.
    public var selectedId: String?

    @ObservationIgnored private let client: (any AllEventsClient)?
    @ObservationIgnored private let from: EpochMicroseconds?
    @ObservationIgnored private let agentId: String?
    @ObservationIgnored private let projectId: String?
    /// The kinds the page's chip lets through; nil for all.
    @ObservationIgnored private let kinds: [EventKind]?
    @ObservationIgnored public let geo: GeoData?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var seenIds: Set<String> = []

    public init(
        client: (any AllEventsClient)?, host: String, from: EpochMicroseconds? = nil,
        agentId: String? = nil, projectId: String? = nil, kinds: [EventKind]? = nil,
        geo: GeoData? = nil,
        now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current
    ) {
        self.client = client
        self.host = host
        self.from = from
        self.agentId = agentId
        self.projectId = projectId
        self.kinds = kinds
        self.geo = geo
        self.now = now
        self.timeZone = timeZone
    }

    public var hasMap: Bool { geo != nil }
    /// The sheet's map is not live.
    public var mapRows: [NetworkRowText] { [] }
    public var canLoadMore: Bool { cursor != nil && rows.count < Self.maxKept }

    /// The request of the host, without a cursor for the first page.
    public func request(cursor: String? = nil) -> AllEventsRequest {
        AllEventsRequest(
            from: from, agentId: agentId, projectId: projectId, kinds: kinds, networkOnly: true,
            limit: Self.pageSize, cursor: cursor, totals: false, host: host)
    }

    /// The rows that pass the place picked on the map.
    public var shownRows: [ActivityRow] {
        guard let placeFilter, let geo else { return rows }
        return zip(rows, items).filter { _, item in
            NetworkMapModel.place(of: item.event, in: geo)?.id == placeFilter
        }.map(\.0)
    }

    /// The place of the hovered request; nil when none is hovered or it has no place.
    public var hoveredPlace: String? {
        guard let hoveredId, let geo,
            let index = rows.firstIndex(where: { $0.id == hoveredId })
        else { return nil }
        return NetworkMapModel.place(of: items[index].event, in: geo)?.id
    }

    /// Every loaded request's place, or only the hovered request's (none when it has no place).
    public var shownMap: NetworkMapSummary {
        guard let hoveredId, rows.contains(where: { $0.id == hoveredId }) else { return map }
        return map.keeping(hoveredPlace.map { [$0] } ?? [])
    }

    /// The event of the open detail.
    public var selectedItem: AllEventsItem? {
        guard let selectedId, let index = rows.firstIndex(where: { $0.id == selectedId })
        else { return nil }
        return items[index]
    }

    public func refresh() async {
        generation += 1
        let mine = generation
        guard let client else {
            hasLoaded = true
            return
        }
        isLoading = true
        isLoadingMore = false
        do {
            let page = try await client.allEvents(request())
            guard mine == generation else { return }
            rows = []
            items = []
            seenIds = []
            absorb(page)
            errorText = nil
        } catch {
            guard mine == generation else { return }
            rows = []
            items = []
            seenIds = []
            cursor = nil
            rebuildMap()
            errorText = AppModel.describe(error)
        }
        hasLoaded = true
        isLoading = false
    }

    /// The next 50 requests. A refused cursor starts again from the first page.
    public func loadMore() async {
        guard let client, let cursor, canLoadMore, !isLoading, !isLoadingMore else { return }
        let mine = generation
        isLoadingMore = true
        do {
            let page = try await client.allEvents(request(cursor: cursor))
            guard mine == generation else { return }
            absorb(page)
            errorText = nil
            isLoadingMore = false
        } catch {
            guard mine == generation else { return }
            isLoadingMore = false
            if (error as? AviaryError)?.code == .invalidState {
                await refresh()
            } else {
                errorText = AppModel.describe(error)
            }
        }
    }

    private func absorb(_ page: AllEventsPage) {
        cursor = page.nextCursor
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now())
        for item in page.items where rows.count < Self.maxKept {
            let row = ActivityModel.row(item, today: today, calendar: calendar)
            guard seenIds.insert(row.id).inserted else { continue }
            rows.append(row)
            items.append(item)
        }
        rebuildMap()
    }

    private func rebuildMap() {
        guard let geo else {
            map = .empty
            return
        }
        map = NetworkMapModel.summarize(events: items.map(\.event), geo: geo)
        if let place = placeFilter, !map.dots.contains(where: { $0.id == place }) {
            placeFilter = nil
        }
    }
}
