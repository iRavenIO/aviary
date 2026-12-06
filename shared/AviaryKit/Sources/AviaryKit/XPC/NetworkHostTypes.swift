import Foundation

// The `networkHosts` call (amendment C67, protocol 30): the hosts of the network requests of all
// runs, one row per host, newest first (by the time the host was last seen), in pages with a
// cursor. Read only. It feeds the Network page; the requests of one host come from `allEvents`
// with its `host` filter.

/// `networkHosts(request)`: one page of host rows.
public struct NetworkHostsRequest: Codable, Sendable, Equatable {
    public static let defaultLimit = 20
    /// The most rows one reply carries.
    public static let maxLimit = 100
    /// The longest cursor, in bytes. It holds the host in hex, so it is longer than the cursor
    /// of `allEvents`.
    public static let maxCursorBytes = 1024

    /// Only requests at or after this time, microseconds since the epoch. Nil for no lower bound.
    public var from: EpochMicroseconds?
    /// Only requests at or before this time. Nil for no upper bound.
    public var to: EpochMicroseconds?
    /// Only requests of runs of this agent.
    public var agentId: String?
    /// Only requests of runs of this project.
    public var projectId: String?
    /// 1 to `maxLimit`.
    public var limit: Int
    /// The `nextCursor` of the previous page, for the same filters; nil for the first page.
    public var cursor: String?

    public init(
        from: EpochMicroseconds? = nil, to: EpochMicroseconds? = nil, agentId: String? = nil,
        projectId: String? = nil, limit: Int = NetworkHostsRequest.defaultLimit,
        cursor: String? = nil
    ) {
        self.from = from
        self.to = to
        self.agentId = agentId
        self.projectId = projectId
        self.limit = limit
        self.cursor = cursor
    }

    /// The first rule the request breaks, as an `invalidState` error; nil when it is sound. It
    /// never echoes the request's text.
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
        if let agentId, !AllEventsRequest.isValidId(agentId) {
            return AviaryError(.invalidState, message: "The agent id is not valid.")
        }
        if let projectId, !AllEventsRequest.isValidId(projectId) {
            return AviaryError(.invalidState, message: "The project id is not valid.")
        }
        if let cursor, cursor.isEmpty || cursor.utf8.count > Self.maxCursorBytes {
            return AviaryError(.invalidState, message: "The cursor is not valid.")
        }
        return nil
    }
}

/// One host of `networkHosts`: what the requests to it add up to.
public struct NetworkHostSummary: Codable, Sendable, Equatable, Identifiable {
    /// The count of time buckets of the mini timeline.
    public static let bucketCount = 24
    /// The most addresses one row carries.
    public static let maxAddresses = 8

    /// The host name, as the requests' `host` attribute gives it.
    public var host: String
    /// Runs with at least one request to the host.
    public var runs: Int
    /// The requests to the host, blocked ones included.
    public var requests: Int
    /// The requests the gateway blocked.
    public var blocked: Int
    public var bytesUp: Int64
    public var bytesDown: Int64
    /// The first and the last request, microseconds since the epoch.
    public var firstTs: EpochMicroseconds
    public var lastTs: EpochMicroseconds
    /// `bucketCount` request counts over the page's window (`NetworkHostsPage.windowStart` to
    /// `windowEnd`), oldest first.
    public var buckets: [Int]
    /// The public addresses the host's connections reached, at most `maxAddresses`, sorted.
    public var addresses: [String]

    public var id: String { host }

    public init(
        host: String, runs: Int, requests: Int, blocked: Int, bytesUp: Int64, bytesDown: Int64,
        firstTs: EpochMicroseconds, lastTs: EpochMicroseconds, buckets: [Int],
        addresses: [String]
    ) {
        self.host = host
        self.runs = runs
        self.requests = requests
        self.blocked = blocked
        self.bytesUp = bytesUp
        self.bytesDown = bytesDown
        self.firstTs = firstTs
        self.lastTs = lastTs
        self.buckets = buckets
        self.addresses = addresses
    }
}

/// The reply of `networkHosts`.
public struct NetworkHostsPage: Codable, Sendable, Equatable {
    /// At most `NetworkHostsRequest.limit` rows, newest first (by `lastTs`, then host).
    public var rows: [NetworkHostSummary]
    /// Pass it as `cursor` with the same filters for the next page; nil when there is none.
    public var nextCursor: String?
    /// The window of the buckets, the same on every page of one listing. Nil when there is no
    /// request at all.
    public var windowStart: EpochMicroseconds?
    public var windowEnd: EpochMicroseconds?
    /// On a first page: the blocked requests that have no place, because they were refused
    /// before any connection. Nil on a later page.
    public var unplacedBlocked: Int?

    public init(
        rows: [NetworkHostSummary], nextCursor: String?, windowStart: EpochMicroseconds? = nil,
        windowEnd: EpochMicroseconds? = nil, unplacedBlocked: Int? = nil
    ) {
        self.rows = rows
        self.nextCursor = nextCursor
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.unplacedBlocked = unplacedBlocked
    }
}
