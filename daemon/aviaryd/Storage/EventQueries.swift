import AviaryKit
import Darwin
import Foundation
import GRDB

// The reads behind the `events` and `networkCoverage` calls (M5 plan, rulings E1, E2, E6).
// Every value is a bound parameter. The only text built into a statement is a list of `?`
// marks whose length comes from a count that is bounded first, never from the caller's data.

extension GRDB.Database {
    /// The most bytes of events in one reply page, as the sum of `eventBytes` (4 MiB).
    public static let maxPageBytes = 4 << 20

    /// A cheap size of an event: its text, its attrs as JSON and a fixed share for the rest.
    static func eventBytes(_ event: Event) -> Int {
        let attrs = (try? JSONEncoder().encode(event.attrs))?.count ?? 0
        return event.summary.utf8.count + attrs + 512
    }

    /// The events that fit in `maxPageBytes`, at least one. A page keeps the oldest first; a
    /// tail keeps the newest.
    static func fitted(_ events: [Event], newestFirst: Bool) -> [Event] {
        var total = 0
        var kept = 0
        let ordered = newestFirst ? Array(events.reversed()) : events
        for event in ordered {
            total += eventBytes(event)
            if total > maxPageBytes && kept > 0 { break }
            kept += 1
        }
        if kept == events.count { return events }
        return newestFirst ? Array(ordered.prefix(kept).reversed()) : Array(ordered.prefix(kept))
    }

    /// One page of a run's events for `request`, read in one transaction, or nil when the run
    /// does not exist. The request must have passed `EventsRequest.violation`; the bounds are
    /// applied again here, so a caller that forgot cannot make a reply larger than the caps.
    ///
    /// Spec is silent: an empty `kinds` list matches no event (nil matches every kind).
    public func eventsPage(_ request: EventsRequest, run: RunID) throws -> EventsPage? {
        guard
            let stateText = try String.fetchOne(
                self, sql: "SELECT state FROM runs WHERE id = ?", arguments: [run.rawValue])
        else { return nil }
        guard let state = RunState(rawValue: stateText) else {
            throw AviaryError(.internal, message: "The run \(run.rawValue) has an unknown state.")
        }
        let kinds = Self.distinctKinds(request.kinds)

        var events: [Event]
        var hasMore = false
        var lastId = max(request.afterId, 0)
        if let tail = request.tail {
            events = try newestEvents(run: run, count: tail, kinds: kinds)
            lastId = events.last?.id ?? 0
        } else {
            let limit = min(max(request.limit, 1), EventsRequest.maxLimit)
            // One more than asked for tells whether another page waits.
            events = try eventsAfter(run: run, afterId: lastId, limit: limit + 1, kinds: kinds)
            if events.count > limit {
                hasMore = true
                events.removeLast(events.count - limit)
            }
            lastId = events.last?.id ?? lastId
        }
        // The byte cap (review A-3): keep the oldest events of a page, or the newest of a tail,
        // while they fit; at least one stays.
        let fitted = Self.fitted(events, newestFirst: request.tail != nil)
        if fitted.count < events.count {
            events = fitted
            if request.tail == nil {
                hasMore = true
                lastId = events.last?.id ?? lastId
            }
        }
        var refreshed = try eventRows(run: run, ids: request.refreshIds)
        // The address of an exchange event comes from its connection (C67): one query for the
        // page and its refreshed rows together.
        let filled = try fillingAddresses(events + refreshed)
        events = Array(filled.prefix(events.count))
        refreshed = Array(filled.dropFirst(events.count))
        return EventsPage(
            events: events, refreshed: refreshed, lastId: lastId, hasMore: hasMore, state: state)
    }

    /// Events of `run` with an id above `afterId`, ascending, at most `limit`.
    public func eventsAfter(
        run: RunID, afterId: Int, limit: Int, kinds: [EventKind]? = nil
    ) throws -> [Event] {
        let kinds = Self.distinctKinds(kinds)
        if let kinds, kinds.isEmpty { return [] }
        var arguments: StatementArguments = [run.rawValue, max(afterId, 0)]
        var sql = "SELECT * FROM events WHERE runId = ? AND id > ?"
        if let kinds {
            sql += " AND kind IN (\(Self.marks(kinds.count)))"
            arguments += StatementArguments(kinds.map(\.rawValue))
        }
        sql += " ORDER BY id ASC LIMIT ?"
        arguments += [min(max(limit, 0), EventsRequest.maxTail + 1)]
        return try Event.fetchAll(self, sql: sql, arguments: arguments)
    }

    /// The newest `count` events of `run`, ascending (the first load of the Timeline).
    public func newestEvents(
        run: RunID, count: Int, kinds: [EventKind]? = nil
    ) throws -> [Event] {
        let kinds = Self.distinctKinds(kinds)
        if let kinds, kinds.isEmpty { return [] }
        var arguments: StatementArguments = [run.rawValue]
        var sql = "SELECT * FROM events WHERE runId = ?"
        if let kinds {
            sql += " AND kind IN (\(Self.marks(kinds.count)))"
            arguments += StatementArguments(kinds.map(\.rawValue))
        }
        sql += " ORDER BY id DESC LIMIT ?"
        arguments += [min(max(count, 0), EventsRequest.maxTail)]
        return try Event.fetchAll(self, sql: sql, arguments: arguments).reversed()
    }

    /// The current rows of the events with these ids, ascending. Ids of other runs, missing
    /// ids and ids beyond the first `EventsRequest.maxRefreshIds` give no row.
    public func eventRows(run: RunID, ids: [Int]) throws -> [Event] {
        let wanted = Array(Set(ids.filter { $0 >= 0 }).sorted().prefix(EventsRequest.maxRefreshIds))
        if wanted.isEmpty { return [] }
        return try Event.fetchAll(
            self,
            sql: """
                SELECT * FROM events WHERE runId = ? AND id IN (\(Self.marks(wanted.count)))
                ORDER BY id ASC
                """,
            arguments: StatementArguments([run.rawValue]) + StatementArguments(wanted))
    }

    /// The numbers of the coverage strip (spec 5.8), counted from `connections`, `exchanges`
    /// and `drop_counters`.
    ///
    /// Spec is silent: `blocked` counts connections whose visibility is `blocked` or `dropped`
    /// or whose status is `blocked` or `refused`, plus the requests the gateway blocked.
    public func networkCoverage(run: RunID) throws -> NetworkCoverage {
        let row = try Row.fetchOne(
            self,
            sql: """
                SELECT COUNT(*) AS total,
                    COALESCE(SUM(visibility = 'inspected'), 0) AS inspected,
                    COALESCE(SUM(visibility = 'metadata-only'), 0) AS metadata,
                    COALESCE(SUM(visibility IN ('blocked', 'dropped')
                        OR status IN ('blocked', 'refused')), 0) AS blocked
                FROM connections WHERE runId = ?
                """,
            arguments: [run.rawValue])
        let blockedRequests =
            try Int.fetchOne(
                self, sql: "SELECT COUNT(*) FROM exchanges WHERE runId = ? AND blocked = 1",
                arguments: [run.rawValue]) ?? 0
        let packets =
            try Int64.fetchOne(
                self,
                sql: "SELECT packets FROM drop_counters WHERE runId = ? AND kind = 'ipv6'",
                arguments: [run.rawValue]) ?? 0
        return NetworkCoverage(
            connections: row?["total"] ?? 0, inspected: row?["inspected"] ?? 0,
            metadataOnly: row?["metadata"] ?? 0,
            blocked: (row?["blocked"] ?? 0) + blockedRequests,
            droppedIPv6Packets: Int(clamping: packets),
            destinations: try networkDestinations(run: run))
    }

    /// The public places of the run's connections, from the `connections` table. Grouped by
    /// address and name, largest bytes first, at most `NetworkDestination.maxCount`.
    ///
    /// Left out: DNS flows, rows with no address, and every address that is not a public one by
    /// `PublicAddress` (decided on the parsed address, an unparsable one included). The
    /// grouping is in SQL; the exclusion needs the parsed address, so it runs on the groups.
    /// Spec is silent: a group counts as blocked by the rule of the coverage strip (visibility
    /// `blocked` or `dropped`, status `blocked` or `refused`).
    public func networkDestinations(run: RunID) throws -> [NetworkDestination] {
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT address, name, COUNT(*) AS connections,
                    COALESCE(SUM(bytesUp), 0) + COALESCE(SUM(bytesDown), 0) AS bytes,
                    COALESCE(SUM(visibility IN ('blocked', 'dropped')
                        OR status IN ('blocked', 'refused')), 0) AS blocked
                FROM connections
                WHERE runId = ? AND protocol != 'dns' AND address IS NOT NULL AND address != ''
                GROUP BY address, name
                """,
            arguments: [run.rawValue])
        var found: [NetworkDestination] = []
        for row in rows {
            let address: String = row["address"]
            guard PublicAddress.isPublic(address) else { continue }
            let name: String? = row["name"]
            found.append(
                NetworkDestination(
                    address: address, name: name?.isEmpty == true ? nil : name,
                    connections: row["connections"] ?? 0, bytes: row["bytes"] ?? 0,
                    blocked: row["blocked"] ?? 0))
        }
        found.sort {
            $0.bytes != $1.bytes
                ? $0.bytes > $1.bytes
                : ($0.address, $0.name ?? "") < ($1.address, $1.name ?? "")
        }
        return Array(found.prefix(NetworkDestination.maxCount))
    }

    /// What `eventBlobHash` found.
    public enum EventBlobLookup: Sendable, Equatable {
        case noRun, noEvent, noName
        case hash(String)
    }

    /// The hash that event `eventId` of `run` gives for the blob `name` in its `blobs`. The
    /// event is looked up by run and id together, so an id of another run finds nothing. A value
    /// that is not a blob hash is the same as no name. `name` is a bound parameter.
    public func eventBlobHash(run: RunID, eventId: Int, name: String) throws -> EventBlobLookup {
        guard
            try Int.fetchOne(
                self, sql: "SELECT 1 FROM runs WHERE id = ?", arguments: [run.rawValue]) != nil
        else { return .noRun }
        guard
            let row = try Row.fetchOne(
                self, sql: "SELECT blobs FROM events WHERE runId = ? AND id = ?",
                arguments: [run.rawValue, eventId])
        else { return .noEvent }
        guard let blobs = try StoredColumn.json(RecordJSON.self, row, "blobs"),
            case .object(let members) = blobs, case .string(let hash)? = members[name],
            ContentHash.isSHA256Hex(hash)
        else { return .noName }
        return .hash(hash)
    }

    /// The rules added and removed during `run` (M5 ruling E32), oldest first: the `system` events
    /// of the host VM source whose `note` is `rule-added` or `rule-removed`.
    public func ruleChanges(run: RunID) throws -> [RuleChange] {
        let events = try Event.fetchAll(
            self,
            sql: """
                SELECT * FROM events WHERE runId = ? AND kind = 'system' AND source = 'host.vm'
                    AND json_extract(attrs, '$.note') IN ('rule-added', 'rule-removed')
                ORDER BY id ASC LIMIT 4000
                """,
            arguments: [run.rawValue])
        return events.compactMap { event in
            guard case .object(let attrs)? = event.attrs, case .string(let note)? = attrs["note"],
                note == "rule-added" || note == "rule-removed",
                case .string(let id)? = attrs["ruleId"]
            else { return nil }
            var host = ""
            if case .string(let text)? = attrs["host"] { host = text }
            return RuleChange(added: note == "rule-added", ruleId: id, host: host)
        }
    }

    /// The network mode the run was last switched to (`to` of the newest `mode-changed` event),
    /// or nil when it was never switched (M5 ruling E39). The filter comes before the cut.
    public func lastModeChange(run: RunID) throws -> String? {
        try String.fetchOne(
            self,
            sql: """
                SELECT json_extract(attrs, '$.to') FROM events
                WHERE runId = ? AND kind = 'system' AND source = 'host.vm'
                    AND json_extract(attrs, '$.note') = 'mode-changed'
                ORDER BY id DESC LIMIT 1
                """,
            arguments: [run.rawValue])
    }

    /// `nil` stays nil; a list loses its duplicates (there are 15 kinds, so it stays short).
    private static func distinctKinds(_ kinds: [EventKind]?) -> [EventKind]? {
        guard let kinds else { return nil }
        var seen = Set<EventKind>()
        return kinds.filter { seen.insert($0).inserted }
    }

    /// `count` question marks joined by commas; `count` is a bounded number, not caller text.
    private static func marks(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }
}

extension BlobStore {
    /// The blob store of the data folder that holds `database`, or nil when that folder cannot be
    /// opened. Nothing is created. A caller with a temporary database gets a temporary store, so
    /// it can never reach another folder.
    public static func beside(_ database: AviaryDatabase) -> BlobStore? {
        guard
            let folder = try? DataFolder.openReadOnly(
                root: database.url.deletingLastPathComponent())
        else { return nil }
        return BlobStore(folder: folder)
    }
}

/// One rule added or removed during a run, read back from its event (M5 ruling E32).
public struct RuleChange: Sendable, Equatable {
    public var added: Bool
    public var ruleId: String
    public var host: String
}

/// Whether an address text names a place on the public internet. Decided on the parsed address,
/// never on a string prefix. False for: an unparsable text (a zone, a port, a name), the
/// unspecified, loopback, link-local and private ranges of IPv4 and IPv6, and the DNS pool of
/// the gateway (198.18.0.0/15), which is not a real place. An IPv4 address inside an IPv6
/// `::ffff:` form is judged as IPv4.
enum PublicAddress {
    static func isPublic(_ text: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            return isPublicV4(withUnsafeBytes(of: &v4) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF {
                return isPublicV4(Array(b[12...]))
            }
            // ::, ::1, and the IPv4-compatible ::a.b.c.d form, which names no public place.
            if b[0..<12].allSatisfy({ $0 == 0 }) { return false }
            if b[0] & 0xFE == 0xFC { return false }  // fc00::/7, unique local
            if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return false }  // fe80::/10, link-local
            return true
        }
        return false
    }

    private static func isPublicV4(_ b: [UInt8]) -> Bool {
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _): return false
        case (169, 254): return false
        case (172, 16...31): return false
        case (192, 168): return false
        case (198, 18...19): return false
        default: return true
        }
    }
}
