import Foundation

// The `allEvents` call (premium plan, task C1, protocol 25): one read-only query over the events
// of all runs, for the Activity and Network pages. Newest first, paged with a cursor that names
// the last event returned, so events added between pages never move an item from one page to
// another. The events have the same form as those of `events`.

/// `allEvents(request)`: one page of the events of all runs, newest first.
public struct AllEventsRequest: Codable, Sendable, Equatable {
    public static let defaultLimit = 200
    /// The most events one reply carries, as for `events`.
    public static let maxLimit = 500
    /// The longest agent id or project id, in bytes (the daemon's limit of a name).
    public static let maxIdBytes = 128
    /// The longest cursor, in bytes.
    public static let maxCursorBytes = 256
    /// The most kinds a request may name (there are 16).
    public static let maxKinds = 32
    /// The longest host name of the `host` filter, in bytes (a DNS name is at most 253).
    public static let maxHostBytes = 253
    /// The kinds that are network events.
    public static let networkKinds: [EventKind] = [.net, .dns, .blocked]

    /// Only events at or after this time, microseconds since the epoch. Nil for no lower bound.
    public var from: EpochMicroseconds?
    /// Only events at or before this time. Nil for no upper bound.
    public var to: EpochMicroseconds?
    /// Only events of runs of this agent.
    public var agentId: String?
    /// Only events of runs of this project (the run's `projectId`).
    public var projectId: String?
    /// Only these kinds; nil for every kind. An empty list matches nothing.
    public var kinds: [EventKind]?
    /// Only network events (`net`, `dns`, `blocked`); combined with `kinds` when both are set.
    public var networkOnly: Bool
    /// 1 to `maxLimit`.
    public var limit: Int
    /// The `nextCursor` of the previous page, for the same filters; nil for the first page.
    public var cursor: String?
    /// Ask for `totals` on the first page (no cursor). Ignored with a cursor.
    public var totals: Bool
    /// Only events whose `host` attribute is exactly this name (amendment C67, protocol 30);
    /// nil for every host. Optional on the wire: a request without it decodes.
    public var host: String?

    public init(
        from: EpochMicroseconds? = nil, to: EpochMicroseconds? = nil, agentId: String? = nil,
        projectId: String? = nil, kinds: [EventKind]? = nil, networkOnly: Bool = false,
        limit: Int = AllEventsRequest.defaultLimit, cursor: String? = nil, totals: Bool = false,
        host: String? = nil
    ) {
        self.from = from
        self.to = to
        self.agentId = agentId
        self.projectId = projectId
        self.kinds = kinds
        self.networkOnly = networkOnly
        self.limit = limit
        self.cursor = cursor
        self.totals = totals
        self.host = host
    }

    /// True when an id is not empty, within `maxIdBytes`, and has no control character.
    static func isValidId(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxIdBytes
            && !text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// True when a host name is not empty, within `maxHostBytes`, and has no control character
    /// and no space.
    public static func isValidHost(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxHostBytes
            && !text.unicodeScalars.contains { $0.value <= 0x20 || $0.value == 0x7F }
    }

    /// The first rule the request breaks, as an `invalidState` error; nil when it is sound. It
    /// never echoes the request's text. The daemon also checks that the cursor parses and
    /// belongs to these filters.
    public var violation: AviaryError? {
        if !(1...Self.maxLimit).contains(limit) {
            return AviaryError(.invalidState, message: "limit must be from 1 to \(Self.maxLimit).")
        }
        if let from, from < 0 {
            return AviaryError(.invalidState, message: "from must not be negative.")
        }
        if let to, to < 0 {
            return AviaryError(.invalidState, message: "to must not be negative.")
        }
        if let from, let to, from > to {
            return AviaryError(.invalidState, message: "from must not be after to.")
        }
        if let agentId, !Self.isValidId(agentId) {
            return AviaryError(.invalidState, message: "The agent id is not valid.")
        }
        if let projectId, !Self.isValidId(projectId) {
            return AviaryError(.invalidState, message: "The project id is not valid.")
        }
        if let kinds, kinds.count > Self.maxKinds {
            return AviaryError(
                .invalidState, message: "kinds may hold at most \(Self.maxKinds) kinds.")
        }
        if let host, !Self.isValidHost(host) {
            return AviaryError(.invalidState, message: "The host is not valid.")
        }
        if let cursor, cursor.isEmpty || cursor.utf8.count > Self.maxCursorBytes {
            return AviaryError(.invalidState, message: "The cursor is not valid.")
        }
        return nil
    }

    /// The kinds the request matches after `networkOnly`, without duplicates, in a fixed order;
    /// nil for every kind.
    public var effectiveKinds: [EventKind]? {
        var set: Set<EventKind>?
        if let kinds { set = Set(kinds) }
        if networkOnly {
            set = (set ?? Set(Self.networkKinds)).intersection(Self.networkKinds)
        }
        guard let set else { return nil }
        return set.sorted { $0.rawValue < $1.rawValue }
    }
}

/// One event of `allEvents`, with the run it belongs to as the run list gives it.
public struct AllEventsItem: Codable, Sendable, Equatable {
    /// The event, in the form `events` returns; its `runId` names the run.
    public var event: Event
    /// The run's agent id.
    public var agentId: String
    /// The run's project id.
    public var projectId: String
    /// The name the person gave the run; nil when none.
    public var title: String?

    public init(event: Event, agentId: String, projectId: String, title: String? = nil) {
        self.event = event
        self.agentId = agentId
        self.projectId = projectId
        self.title = title
    }
}

/// The totals of one agent over the request's time range, agent and project. `kinds` and
/// `networkOnly` do not narrow them, so the page's kind filter cannot hide the tokens.
public struct AgentTotals: Codable, Sendable, Equatable {
    /// The most agents one reply carries.
    public static let maxCount = 200

    public var agentId: String
    /// Runs with at least one event in the range.
    public var runs: Int
    /// `net` events: the requests the gateway recorded.
    public var requests: Int
    /// The sum of `inputTokens` of the `context` events; nil when none carried it.
    public var inputTokens: Int64?
    /// The sum of `outputTokens` of the `context` events; nil when none carried it.
    public var outputTokens: Int64?
    /// The sum of `costUsd` of the `context` events; nil when none carried it.
    public var costUsd: Double?

    public init(
        agentId: String, runs: Int, requests: Int, inputTokens: Int64? = nil,
        outputTokens: Int64? = nil, costUsd: Double? = nil
    ) {
        self.agentId = agentId
        self.runs = runs
        self.requests = requests
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.costUsd = costUsd
    }
}

/// The reply of `allEvents`.
public struct AllEventsPage: Codable, Sendable, Equatable {
    /// At most `AllEventsRequest.limit` events, newest first (by time, then run id, then id).
    public var items: [AllEventsItem]
    /// Pass it as `cursor` with the same filters for the next page; nil when there is none.
    public var nextCursor: String?
    /// Per agent, by agent id, at most `AgentTotals.maxCount`. Only on a first page that asked
    /// for them; nil otherwise.
    public var totals: [AgentTotals]?

    public init(items: [AllEventsItem], nextCursor: String?, totals: [AgentTotals]? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.totals = totals
    }
}
