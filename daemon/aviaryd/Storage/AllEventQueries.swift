import AviaryKit
import CryptoKit
import Foundation
import GRDB

// The read behind the `allEvents` call (premium plan task C1): the events of all runs, newest
// first, paged in the store with a keyset cursor, and the totals per agent. Read only. Every
// value is a bound parameter; the only text built into a statement is a list of `?` marks whose
// length is bounded first, and fixed JSON paths from `TraceKeys`.

/// The cursor of `allEvents`: the last event a page returned, by its sort key (time, run id,
/// event id), and a fingerprint of the filters it was made for. The client treats it as opaque.
/// Form: `c1.<ts>.<id>.<fingerprint>.<run id>`.
struct AllEventsCursor: Equatable {
    static let version = "c1"
    /// Hex digits of the fingerprint.
    static let fingerprintLength = 16

    let ts: Int64
    let id: Int
    let fingerprint: String
    let runId: RunID

    var text: String { "\(Self.version).\(ts).\(id).\(fingerprint).\(runId.rawValue)" }

    /// The cursor a text names, or nil when it does not have the form.
    static func parse(_ text: String) -> AllEventsCursor? {
        guard text.utf8.count <= AllEventsRequest.maxCursorBytes else { return nil }
        let parts = text.split(separator: ".", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == version,
            isDigits(parts[1]), parts[1].count <= 19, let ts = Int64(parts[1]),
            isDigits(parts[2]), parts[2].count <= 18, let id = Int(parts[2]), id >= 1,
            parts[3].utf8.count == fingerprintLength,
            parts[3].utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }),
            let run = RunID(rawValue: String(parts[4]))
        else { return nil }
        return AllEventsCursor(ts: ts, id: id, fingerprint: String(parts[3]), runId: run)
    }

    private static func isDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// The filters that decide which events a page holds; `limit` and `totals` are not part.
    private struct Filters: Encodable {
        let from: Int64?
        let to: Int64?
        let agentId: String?
        let projectId: String?
        let kinds: [String]?
        let host: String?
    }

    /// A short hash of the request's filters, so a cursor of other filters is refused.
    static func fingerprint(_ request: AllEventsRequest) -> String {
        let filters = Filters(
            from: request.from, to: request.to, agentId: request.agentId,
            projectId: request.projectId, kinds: request.effectiveKinds?.map(\.rawValue),
            host: request.host)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(filters)) ?? Data()
        let digest = SHA256.hash(data: data)
        return digest.prefix(fingerprintLength / 2).map { String(format: "%02x", $0) }.joined()
    }
}

extension GRDB.Database {
    /// The refusal of a cursor that does not parse, belongs to other filters, or names no event.
    /// It does not echo the cursor.
    static var badAllEventsCursor: AviaryError {
        AviaryError(
            .invalidState,
            message: "The cursor is not valid for this request. Ask for the first page again.")
    }

    /// One page of the events of all runs for `request`, newest first. The request is checked
    /// again here (its violation and its cursor), so a caller that forgot cannot widen a page.
    /// An agent or project with no run gives an empty page, not an error.
    public func allEventsPage(_ request: AllEventsRequest) throws -> AllEventsPage {
        if let violation = request.violation { throw violation }
        var after: AllEventsCursor?
        if let text = request.cursor {
            guard let cursor = AllEventsCursor.parse(text),
                cursor.fingerprint == AllEventsCursor.fingerprint(request),
                try Int.fetchOne(
                    self, sql: "SELECT 1 FROM events WHERE runId = ? AND id = ? AND ts = ?",
                    arguments: [cursor.runId.rawValue, cursor.id, cursor.ts]) != nil
            else { throw Self.badAllEventsCursor }
            after = cursor
        }
        let totals = request.cursor == nil && request.totals ? try agentTotals(request) : nil
        let kinds = request.effectiveKinds
        if let kinds, kinds.isEmpty {
            return AllEventsPage(items: [], nextCursor: nil, totals: totals)
        }

        var (conditions, arguments) = Self.rangeConditions(request)
        if let kinds {
            conditions.append("e.kind IN (\(Self.questionMarks(kinds.count)))")
            arguments += StatementArguments(kinds.map(\.rawValue))
        }
        if let after {
            conditions.append("(e.ts, e.runId, e.id) < (?, ?, ?)")
            arguments += [after.ts, after.runId.rawValue, after.id]
        }
        let limit = min(max(request.limit, 1), AllEventsRequest.maxLimit)
        // One more than asked for tells whether another page waits. SQLite keeps only the top
        // rows while it sorts, so the work is bounded in memory.
        arguments += [limit + 1]
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT e.*, r.agentId AS runAgentId, r.projectId AS runProjectId,
                    r.title AS runTitle
                FROM events e JOIN runs r ON r.id = e.runId
                WHERE \(conditions.joined(separator: " AND "))
                ORDER BY e.ts DESC, e.runId DESC, e.id DESC LIMIT ?
                """,
            arguments: arguments)
        var items = try rows.map { row in
            AllEventsItem(
                event: try Event(row: row), agentId: row["runAgentId"],
                projectId: row["runProjectId"], title: row["runTitle"])
        }
        var more = items.count > limit
        if more { items.removeLast(items.count - limit) }
        // The address of an exchange event comes from its connection (C67), one query a page.
        let filled = try fillingAddresses(items.map(\.event))
        for index in items.indices { items[index].event = filled[index] }
        // The byte cap of `events`: keep the newest items while they fit; at least one stays.
        var total = 0
        var kept = 0
        for item in items {
            total +=
                Self.eventBytes(item.event) + item.agentId.utf8.count
                + item.projectId.utf8.count + (item.title?.utf8.count ?? 0)
            if total > Self.maxPageBytes && kept > 0 { break }
            kept += 1
        }
        if kept < items.count {
            items.removeLast(items.count - kept)
            more = true
        }
        var next: String?
        if more, let last = items.last {
            next =
                AllEventsCursor(
                    ts: last.event.ts, id: last.event.id,
                    fingerprint: AllEventsCursor.fingerprint(request), runId: last.event.runId
                ).text
        }
        return AllEventsPage(items: items, nextCursor: next, totals: totals)
    }

    /// The totals per agent over the request's time range, agent and project, by agent id, at
    /// most `AgentTotals.maxCount`. Tokens and cost come from the `context` events (trace
    /// contract section 3), counted only when the value is a number that is not negative.
    public func agentTotals(_ request: AllEventsRequest) throws -> [AgentTotals] {
        let (conditions, arguments) = Self.rangeConditions(request)
        let input = Self.contextNumber(TraceKeys.inputTokens, types: "'integer'")
        let output = Self.contextNumber(TraceKeys.outputTokens, types: "'integer'")
        let cost = Self.contextNumber(TraceKeys.costUsd, types: "'integer', 'real'")
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT r.agentId AS agentId, COUNT(DISTINCT e.runId) AS runs,
                    COALESCE(SUM(e.kind = 'net'), 0) AS requests,
                    COUNT(\(input)) AS inputCount, TOTAL(\(input)) AS inputSum,
                    COUNT(\(output)) AS outputCount, TOTAL(\(output)) AS outputSum,
                    COUNT(\(cost)) AS costCount, TOTAL(\(cost)) AS costSum
                FROM events e JOIN runs r ON r.id = e.runId
                WHERE \(conditions.joined(separator: " AND "))
                GROUP BY r.agentId ORDER BY r.agentId LIMIT ?
                """,
            arguments: arguments + [AgentTotals.maxCount])
        return rows.map { row in
            let inputCount: Int = row["inputCount"]
            let outputCount: Int = row["outputCount"]
            let costCount: Int = row["costCount"]
            let inputSum: Double = row["inputSum"]
            let outputSum: Double = row["outputSum"]
            let costSum: Double = row["costSum"]
            return AgentTotals(
                agentId: row["agentId"], runs: row["runs"], requests: row["requests"],
                inputTokens: inputCount > 0 ? Self.clampedInt64(inputSum) : nil,
                outputTokens: outputCount > 0 ? Self.clampedInt64(outputSum) : nil,
                costUsd: costCount > 0 ? costSum : nil)
        }
    }

    /// The conditions of the time range, agent and project, on `events e` joined to `runs r`.
    static func rangeConditions(_ request: AllEventsRequest)
        -> ([String], StatementArguments)
    {
        var conditions = ["1 = 1"]
        var arguments = StatementArguments()
        if let from = request.from {
            conditions.append("e.ts >= ?")
            arguments += [from]
        }
        if let to = request.to {
            conditions.append("e.ts <= ?")
            arguments += [to]
        }
        if let agent = request.agentId {
            conditions.append("r.agentId = ?")
            arguments += [agent]
        }
        if let project = request.projectId {
            conditions.append("r.projectId = ?")
            arguments += [project]
        }
        if let host = request.host {
            conditions.append("\(attrText("host")) = ?")
            arguments += [host]
        }
        return (conditions, arguments)
    }

    /// The text at `$.key` of an event's attrs, NULL when the attrs are missing or not valid
    /// JSON. `key` is fixed text of this code, never the caller's.
    static func attrText(_ key: String) -> String {
        "(CASE WHEN json_valid(e.attrs) THEN json_extract(e.attrs, '$.\(key)') END)"
    }

    /// The value at `$.key` of a `context` event's attrs when its JSON type is one of `types`
    /// and it is not negative, else NULL. The nested CASE reads the JSON only when it is valid.
    /// `key` and `types` are fixed text of this file, never the caller's.
    private static func contextNumber(_ key: String, types: String) -> String {
        """
        CASE WHEN e.kind = 'context' AND e.attrs IS NOT NULL THEN
            CASE WHEN json_valid(e.attrs) THEN
                CASE WHEN json_type(e.attrs, '$.\(key)') IN (\(types))
                    AND json_extract(e.attrs, '$.\(key)') >= 0
                THEN json_extract(e.attrs, '$.\(key)') END
            END
        END
        """
    }

    static func clampedInt64(_ value: Double) -> Int64 {
        if !value.isFinite || value >= 9.2e18 { return Int64.max }
        return Int64(max(value, 0))
    }

    /// `count` question marks joined by commas; `count` is a bounded number, not caller text.
    private static func questionMarks(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }
}
