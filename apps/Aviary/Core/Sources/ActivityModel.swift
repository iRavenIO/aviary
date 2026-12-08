import AviaryKit
import Foundation
import Observation

/// The span of time the Activity page shows (premium plan, task C2).
public enum ActivityTimeRange: String, CaseIterable, Sendable, Identifiable {
    case lastHour = "Last hour"
    case today = "Today"
    case week = "7 days"
    case all = "All"

    public var id: String { rawValue }
    public var title: String { rawValue }

    /// The lower bound of the range in microseconds since the epoch; nil for no bound. "Today"
    /// starts at midnight in `calendar`'s time zone. The upper bound is always open, so a step
    /// that arrives after the first page is part of the next refresh.
    public func from(now: Date, calendar: Calendar) -> EpochMicroseconds? {
        let start: Date
        switch self {
        case .lastHour: start = now.addingTimeInterval(-3600)
        case .today: start = calendar.startOfDay(for: now)
        case .week: start = now.addingTimeInterval(-7 * 86_400)
        case .all: return nil
        }
        return max(0, EpochMicroseconds((start.timeIntervalSince1970 * 1_000_000).rounded(.down)))
    }
}

/// One row of the Activity page: a step of a run, with the run it belongs to.
public struct ActivityRow: Identifiable, Equatable, Sendable {
    /// Unique over all runs: the run id and the event id.
    public let id: String
    public let runId: String
    public let agentId: String
    public let projectId: String
    /// The name the person gave the run; nil when none.
    public let runTitle: String?
    /// The texts the run's Timeline shows for the same event.
    public let step: TimelineRowText
    /// "14:05:09" for a step of today, "3 Dec 14:05:09" for an older one.
    public let timeText: String
}

/// The tile text of one agent's totals.
public struct ActivityTotalText: Identifiable, Equatable, Sendable {
    public var id: String { agentId }
    public let agentId: String
    /// "3 runs".
    public let value: String
    /// "12 requests · 84K tokens · $0.42"; the token and cost parts only when reported.
    public let detail: String
}

/// The Activity page over the events of all runs (premium plan, task C2): totals per agent,
/// one list of steps newest first, filters by agent, project and time, and "Load more". The
/// Network page uses the same model with `networkOnly`. It holds no view code and no timer.
@MainActor @Observable
public final class ActivityModel {
    /// The most rows kept; "Load more" stops there so memory stays bounded.
    // Spec is silent: the cap of rows held by the page.
    public static let maxKept = 5000

    public private(set) var rows: [ActivityRow] = []
    /// The events behind `rows`, in the same order; the Network page groups them by host.
    public private(set) var items: [AllEventsItem] = []
    public private(set) var totals: [AgentTotals] = []
    public private(set) var agentFilter: String?
    public private(set) var projectFilter: String?
    public private(set) var timeRange: ActivityTimeRange = .today
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "ActivityModel") }
    }
    /// Whether a first page has come back since the model was made.
    public private(set) var hasLoaded = false

    @ObservationIgnored private let client: (any AllEventsClient)?
    @ObservationIgnored private let networkOnly: Bool
    @ObservationIgnored private let kinds: [EventKind]?
    @ObservationIgnored private let pageSize: Int
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var seenIds: Set<String> = []
    private var seenAgents: Set<String> = []
    private var seenProjects: Set<String> = []

    /// - Parameters:
    ///   - client: the daemon's `allEvents`; nil when the app has no daemon to ask.
    ///   - networkOnly: only `net`, `dns` and `blocked` events (the Network page).
    ///   - kinds: the kinds asked for; by default those the Timeline makes a row of.
    ///   - pageSize: events per page, 1 to `AllEventsRequest.maxLimit`.
    ///   - now: the clock for the time range. Tests pass a fixed one.
    ///   - timeZone: for "Today" and the row times.
    public init(
        client: (any AllEventsClient)?, networkOnly: Bool = false,
        kinds: [EventKind]? = RunTimelineModel.filterKinds,
        pageSize: Int = AllEventsRequest.defaultLimit,
        now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current
    ) {
        self.client = client
        self.networkOnly = networkOnly
        self.kinds = kinds
        self.pageSize = min(max(1, pageSize), AllEventsRequest.maxLimit)
        self.now = now
        self.timeZone = timeZone
    }

    /// Whether a next page exists and the cap is not reached.
    public var canLoadMore: Bool { cursor != nil && rows.count < Self.maxKept }

    /// The agents the filter offers: those seen in totals and rows, plus the current choice.
    public var agentChoices: [String] {
        seenAgents.union(agentFilter.map { [$0] } ?? []).sorted()
    }

    /// The projects the filter offers: those seen in rows, plus the current choice.
    public var projectChoices: [String] {
        seenProjects.union(projectFilter.map { [$0] } ?? []).sorted()
    }

    /// The tile text of each agent's totals, in the order of `totals`.
    public var totalTexts: [ActivityTotalText] { totals.map(Self.totalText) }

    // MARK: Filters

    public func setAgent(_ id: String?) async {
        guard id != agentFilter else { return }
        agentFilter = id
        await refresh()
    }

    public func setProject(_ id: String?) async {
        guard id != projectFilter else { return }
        projectFilter = id
        await refresh()
    }

    public func setTimeRange(_ range: ActivityTimeRange) async {
        guard range != timeRange else { return }
        timeRange = range
        await refresh()
    }

    // MARK: Loading

    /// The request of the current filters, without a cursor.
    public func request(cursor: String? = nil) -> AllEventsRequest {
        AllEventsRequest(
            from: timeRange.from(now: now(), calendar: calendar), agentId: agentFilter,
            projectId: projectFilter, kinds: kinds, networkOnly: networkOnly, limit: pageSize,
            cursor: cursor, totals: cursor == nil)
    }

    /// Asks for the first page with totals. A newer refresh wins over an older answer that
    /// comes back late.
    public func refresh() async {
        generation += 1
        let mine = generation
        guard let client else { return }
        isLoading = true
        isLoadingMore = false
        do {
            let page = try await client.allEvents(request())
            guard mine == generation else { return }
            rows = []
            items = []
            seenIds = []
            totals = page.totals ?? []
            absorb(page)
            errorText = nil
        } catch {
            guard mine == generation else { return }
            rows = []
            items = []
            seenIds = []
            totals = []
            cursor = nil
            errorText = AppModel.describe(error)
        }
        hasLoaded = true
        isLoading = false
    }

    /// Asks for the next page. When the daemon refuses the cursor (for example after it
    /// restarted), the list starts again from the first page.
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
        let today = calendar.startOfDay(for: now())
        for total in page.totals ?? [] { seenAgents.insert(total.agentId) }
        for item in page.items where rows.count < Self.maxKept {
            let row = Self.row(item, today: today, calendar: calendar)
            guard seenIds.insert(row.id).inserted else { continue }
            rows.append(row)
            items.append(item)
            seenAgents.insert(item.agentId)
            seenProjects.insert(item.projectId)
        }
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    // MARK: Pure text

    /// The row of one item. The step's texts are those of the run's Timeline; a tool call is
    /// not joined to its result here, as the two may fall on different pages.
    public static func row(_ item: AllEventsItem, today: Date, calendar: Calendar)
        -> ActivityRow
    {
        let step = EventRows.timelineRow(
            item.event, runActive: false, timeZone: calendar.timeZone)
        return ActivityRow(
            id: item.event.runId.rawValue + "/" + String(item.event.id),
            runId: item.event.runId.rawValue,
            agentId: item.agentId, projectId: item.projectId, runTitle: item.title,
            step: step, timeText: timeText(item.event.ts, today: today, calendar: calendar))
    }

    /// "14:05:09" for a time of today, "3 Dec 14:05:09" for an older one.
    public static func timeText(_ ts: EpochMicroseconds, today: Date, calendar: Calendar)
        -> String
    {
        let time = EventRows.time(ts, timeZone: calendar.timeZone)
        let date = Date(timeIntervalSince1970: TimeInterval(ts) / 1_000_000)
        guard date < today else { return time }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "d MMM"
        return formatter.string(from: date) + " " + time
    }

    /// "3 runs" and "12 requests · 84K tokens · $0.42".
    public static func totalText(_ total: AgentTotals) -> ActivityTotalText {
        var parts = [total.requests == 1 ? "1 request" : "\(total.requests) requests"]
        if total.inputTokens != nil || total.outputTokens != nil {
            let sum = (total.inputTokens ?? 0).addingReportingOverflow(total.outputTokens ?? 0)
            parts.append(SessionText.tokens(sum.overflow ? .max : sum.partialValue))
        }
        if let cost = total.costUsd { parts.append(SessionText.cost(cost)) }
        return ActivityTotalText(
            agentId: total.agentId, value: total.runs == 1 ? "1 run" : "\(total.runs) runs",
            detail: parts.joined(separator: " · "))
    }
}
