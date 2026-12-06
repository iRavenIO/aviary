import AviaryKit
import CryptoKit
import Foundation
import GRDB

// The read behind the `networkHosts` call (amendment C67): one row per host of the network
// requests (`net` and `blocked` events) of all runs, newest first by the time the host was last
// seen, in pages with a keyset cursor. Read only. Every value is a bound parameter; the only text
// built into a statement is a list of `?` marks whose length is bounded first, and fixed JSON
// paths of this file.

/// The cursor of `networkHosts`: the last row a page returned (its last time and host), the
/// window of the buckets, and a fingerprint of the filters. The window is fixed by the first
/// page, so later requests do not move a host from one page to another. The client treats it as
/// opaque. Form: `h1.<last ts>.<window start>.<window end>.<fingerprint>.<host in hex>`.
struct NetworkHostsCursor: Equatable {
    static let version = "h1"
    static let fingerprintLength = 16

    let lastTs: Int64
    let windowStart: Int64
    let windowEnd: Int64
    let fingerprint: String
    let host: String

    var text: String {
        let hex = host.utf8.map { String(format: "%02x", $0) }.joined()
        return "\(Self.version).\(lastTs).\(windowStart).\(windowEnd).\(fingerprint).\(hex)"
    }

    /// The cursor a text names, or nil when it does not have the form.
    static func parse(_ text: String) -> NetworkHostsCursor? {
        guard text.utf8.count <= NetworkHostsRequest.maxCursorBytes else { return nil }
        let parts = text.split(separator: ".", maxSplits: 5, omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0] == version,
            let lastTs = number(parts[1]), let start = number(parts[2]),
            let end = number(parts[3]), start <= end,
            parts[4].utf8.count == fingerprintLength, isLowerHex(parts[4]),
            let host = hostFromHex(parts[5]), AllEventsRequest.isValidHost(host)
        else { return nil }
        return NetworkHostsCursor(
            lastTs: lastTs, windowStart: start, windowEnd: end, fingerprint: String(parts[4]),
            host: host)
    }

    private static func number(_ text: Substring) -> Int64? {
        guard !text.isEmpty, text.count <= 19, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        else { return nil }
        return Int64(text)
    }

    private static func isLowerHex(_ text: Substring) -> Bool {
        text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    private static func hostFromHex(_ text: Substring) -> String? {
        guard !text.isEmpty, text.utf8.count % 2 == 0, isLowerHex(text) else { return nil }
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(validating: bytes, as: UTF8.self)
    }

    private struct Filters: Encodable {
        let from: Int64?
        let to: Int64?
        let agentId: String?
        let projectId: String?
    }

    /// A short hash of the request's filters, so a cursor of other filters is refused.
    static func fingerprint(_ request: NetworkHostsRequest) -> String {
        let filters = Filters(
            from: request.from, to: request.to, agentId: request.agentId,
            projectId: request.projectId)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(filters)) ?? Data()
        let digest = SHA256.hash(data: data)
        return digest.prefix(fingerprintLength / 2).map { String(format: "%02x", $0) }.joined()
    }
}

extension GRDB.Database {
    /// The most (host, address) pairs one page reads to find the rows' addresses.
    static let maxHostAddressPairs = 4096

    /// The refusal of a cursor that does not parse or belongs to other filters. It does not
    /// echo the cursor.
    static var badNetworkHostsCursor: AviaryError {
        AviaryError(
            .invalidState,
            message: "The cursor is not valid for this request. Ask for the first page again.")
    }

    /// One page of host rows for `request`, newest first. The request is checked again here.
    public func networkHostsPage(_ request: NetworkHostsRequest) throws -> NetworkHostsPage {
        if let violation = request.violation { throw violation }
        var after: NetworkHostsCursor?
        if let text = request.cursor {
            guard let cursor = NetworkHostsCursor.parse(text),
                cursor.fingerprint == NetworkHostsCursor.fingerprint(request)
            else { throw Self.badNetworkHostsCursor }
            after = cursor
        }
        let range = AllEventsRequest(
            from: request.from, to: request.to, agentId: request.agentId,
            projectId: request.projectId)
        let host = Self.hostText
        var (conditions, arguments) = Self.rangeConditions(range)
        conditions.append("e.kind IN ('net', 'blocked')")

        let unplaced = after == nil ? try unplacedBlockedCount(conditions, arguments) : nil

        conditions.append("\(host) IS NOT NULL AND \(host) != ''")
        let window: (start: Int64, end: Int64)
        if let after {
            window = (after.windowStart, after.windowEnd)
        } else {
            let row = try Row.fetchOne(
                self,
                sql: """
                    SELECT MIN(e.ts) AS first, MAX(e.ts) AS last
                    FROM events e JOIN runs r ON r.id = e.runId
                    WHERE \(conditions.joined(separator: " AND "))
                    """,
                arguments: arguments)
            guard let first: Int64 = row?["first"], let last: Int64 = row?["last"] else {
                return NetworkHostsPage(rows: [], nextCursor: nil, unplacedBlocked: unplaced)
            }
            window = (request.from ?? first, request.to ?? last)
        }
        conditions.append("e.ts >= ? AND e.ts <= ?")
        arguments += [window.start, window.end]

        let limit = min(max(request.limit, 1), NetworkHostsRequest.maxLimit)
        var outer = ""
        var pageArguments = arguments
        if let after {
            outer = "WHERE (lastTs, host) < (?, ?)"
            pageArguments += [after.lastTs, after.host]
        }
        // One more than asked for tells whether another page waits.
        pageArguments += [limit + 1]
        let up = Self.attrCount("bytesUp")
        let down = Self.attrCount("bytesDown")
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT * FROM (
                    SELECT \(host) AS host, COUNT(DISTINCT e.runId) AS runs,
                        COUNT(*) AS requests,
                        COALESCE(SUM(e.kind = 'blocked' OR e.status = 'blocked'), 0) AS blocked,
                        TOTAL(\(up)) AS up, TOTAL(\(down)) AS down,
                        MIN(e.ts) AS firstTs, MAX(e.ts) AS lastTs
                    FROM events e JOIN runs r ON r.id = e.runId
                    WHERE \(conditions.joined(separator: " AND "))
                    GROUP BY 1
                ) \(outer)
                ORDER BY lastTs DESC, host DESC LIMIT ?
                """,
            arguments: pageArguments)
        var found = rows.map { row in
            NetworkHostSummary(
                host: row["host"], runs: row["runs"], requests: row["requests"],
                blocked: row["blocked"], bytesUp: Self.clampedInt64(row["up"]),
                bytesDown: Self.clampedInt64(row["down"]), firstTs: row["firstTs"],
                lastTs: row["lastTs"],
                buckets: Array(repeating: 0, count: NetworkHostSummary.bucketCount), addresses: [])
        }
        let more = found.count > limit
        if more { found.removeLast(found.count - limit) }
        if !found.isEmpty {
            try fillBuckets(&found, conditions, arguments, window: window)
            try fillAddresses(&found, conditions, arguments)
        }
        var next: String?
        if more, let last = found.last {
            next =
                NetworkHostsCursor(
                    lastTs: last.lastTs, windowStart: window.start, windowEnd: window.end,
                    fingerprint: NetworkHostsCursor.fingerprint(request), host: last.host
                ).text
        }
        return NetworkHostsPage(
            rows: found, nextCursor: next, windowStart: window.start, windowEnd: window.end,
            unplacedBlocked: unplaced)
    }

    /// The request counts of the rows in `NetworkHostSummary.bucketCount` equal parts of the window.
    private func fillBuckets(
        _ found: inout [NetworkHostSummary], _ conditions: [String],
        _ arguments: StatementArguments,
        window: (start: Int64, end: Int64)
    ) throws {
        let count = Int64(NetworkHostSummary.bucketCount)
        let span = max(window.end - window.start + 1, 1)
        let hosts = found.map(\.host)
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT \(Self.hostText) AS host,
                    MIN(?, MAX(0, (e.ts - ?) * ? / ?)) AS bucket, COUNT(*) AS n
                FROM events e JOIN runs r ON r.id = e.runId
                WHERE \(conditions.joined(separator: " AND "))
                    AND \(Self.hostText) IN (\(Self.hostMarks(hosts.count)))
                GROUP BY 1, 2
                LIMIT ?
                """,
            arguments: [count - 1, window.start, count, span] + arguments
                + StatementArguments(hosts) + [hosts.count * NetworkHostSummary.bucketCount])
        var index: [String: Int] = [:]
        for (position, row) in found.enumerated() { index[row.host] = position }
        for row in rows {
            let host: String = row["host"]
            let bucket: Int = row["bucket"]
            guard let position = index[host], found[position].buckets.indices.contains(bucket)
            else { continue }
            found[position].buckets[bucket] = row["n"]
        }
    }

    /// The public addresses of the rows: the event's own `address`, else that of its connection
    /// in the same run, and those of the run's connections with the host's name.
    private func fillAddresses(
        _ found: inout [NetworkHostSummary], _ conditions: [String], _ arguments: StatementArguments
    ) throws {
        let hosts = found.map(\.host)
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT DISTINCT \(Self.hostText) AS host,
                    COALESCE(NULLIF(\(Self.attrTextOnly("address")), ''), c.address) AS address
                FROM events e JOIN runs r ON r.id = e.runId
                LEFT JOIN connections c
                    ON c.runId = e.runId AND c.id = \(Self.attrInteger("connectionId"))
                WHERE \(conditions.joined(separator: " AND "))
                    AND \(Self.hostText) IN (\(Self.hostMarks(hosts.count)))
                LIMIT ?
                """,
            arguments: arguments + StatementArguments(hosts) + [Self.maxHostAddressPairs])
        // An exchange's own connection is av-proxy's, whose address is the gateway's DNS pool;
        // the server's address is on the connections of the same run with the host's name
        // (av-injector's), the ones the run's own map reads (`networkDestinations`).
        let named = try Row.fetchAll(
            self,
            sql: """
                SELECT DISTINCT h.host AS host, c.address AS address
                FROM (
                    SELECT DISTINCT e.runId AS runId, \(Self.hostText) AS host
                    FROM events e JOIN runs r ON r.id = e.runId
                    WHERE \(conditions.joined(separator: " AND "))
                        AND \(Self.hostText) IN (\(Self.hostMarks(hosts.count)))
                ) h
                JOIN connections c ON c.runId = h.runId AND c.name = h.host
                WHERE c.protocol != 'dns' AND c.address IS NOT NULL AND c.address != ''
                LIMIT ?
                """,
            arguments: arguments + StatementArguments(hosts) + [Self.maxHostAddressPairs])
        var addresses: [String: Set<String>] = [:]
        for row in rows + named {
            let host: String = row["host"]
            guard let address: String = row["address"], PublicAddress.isPublic(address) else {
                continue
            }
            addresses[host, default: []].insert(address)
        }
        for position in found.indices {
            let set = addresses[found[position].host] ?? []
            found[position].addresses = Array(set.sorted().prefix(NetworkHostSummary.maxAddresses))
        }
    }

    /// The blocked requests with no place: no address of their own and no connection of the
    /// same run with an address.
    private func unplacedBlockedCount(_ conditions: [String], _ arguments: StatementArguments)
        throws -> Int
    {
        try Int.fetchOne(
            self,
            sql: """
                SELECT COUNT(*) FROM events e JOIN runs r ON r.id = e.runId
                LEFT JOIN connections c
                    ON c.runId = e.runId AND c.id = \(Self.attrInteger("connectionId"))
                WHERE \(conditions.joined(separator: " AND ")) AND e.kind = 'blocked'
                    AND COALESCE(\(Self.attrTextOnly("address")), '') = ''
                    AND COALESCE(c.address, '') = ''
                """,
            arguments: arguments) ?? 0
    }

    /// The `host` attribute when it is a text, else NULL.
    private static var hostText: String { attrTextOnly("host") }

    /// The text at `$.key` of the attrs when it is a JSON text, else NULL. `key` is fixed text.
    private static func attrTextOnly(_ key: String) -> String {
        """
        (CASE WHEN json_valid(e.attrs) AND json_type(e.attrs, '$.\(key)') = 'text' \
        THEN json_extract(e.attrs, '$.\(key)') END)
        """
    }

    /// The integer at `$.key` of the attrs, else NULL. `key` is fixed text.
    private static func attrInteger(_ key: String) -> String {
        """
        (CASE WHEN json_valid(e.attrs) AND json_type(e.attrs, '$.\(key)') = 'integer' \
        THEN json_extract(e.attrs, '$.\(key)') END)
        """
    }

    /// The integer at `$.key` when it is not negative, else NULL (a byte count).
    private static func attrCount(_ key: String) -> String {
        """
        (CASE WHEN json_valid(e.attrs) AND json_type(e.attrs, '$.\(key)') = 'integer' \
        AND json_extract(e.attrs, '$.\(key)') >= 0 THEN json_extract(e.attrs, '$.\(key)') END)
        """
    }

    /// `count` question marks; `count` is at most `NetworkHostsRequest.maxLimit`.
    private static func hostMarks(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }
}
