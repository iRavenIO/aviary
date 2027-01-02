import AviaryKit
import Foundation
import GRDB

// A run on a cluster has its log there, and this Mac keeps a copy in a database of its own. The records of a place are stored as
// they came, with the hash of their own bytes: this Mac chains nothing anew and signs nothing.

extension GRDB.Database {
    /// The last record of `run` that is here, and its hash.
    public func placeHead(run: RunID) throws -> (number: Int, head: String?) {
        let row = try Row.fetchOne(
            self, sql: "SELECT id, hash FROM events WHERE runId = ? ORDER BY id DESC LIMIT 1",
            arguments: [run.rawValue])
        guard let row else { return (0, nil) }
        return (row["id"], row["hash"])
    }

    /// Adds one record of a place. It has to be the next one and to go on from the last. Words of it that this version does not
    /// know get the weakest meaning here; the bytes stay as they are.
    public func appendPlaceRecord(run: RunID, number: Int, record: Data) throws {
        let (last, head) = try placeHead(run: run)
        guard number == last + 1, CanonicalEvent.members(of: record) != nil,
            let members = try? JSONDecoder().decode([String: RecordJSON].self, from: record),
            members["seq"] == .int(Int64(number)), members["run_id"] == .string(run.rawValue),
            members["prev_hash"] == head.map({ .string($0) }), case .int(let ts)? = members["ts"]
        else {
            throw AviaryError(
                .invalidState, message: "A record of the place does not go on from the last one.")
        }
        func text(_ name: String) -> String? {
            if case .string(let text)? = members[name] { text } else { nil }
        }
        func whole(_ name: String) -> Int64? {
            if case .int(let number)? = members[name] { number } else { nil }
        }
        let source = text("origin").flatMap(EventSource.init(rawValue:))
        var blobs: RecordJSON?
        if case .object(let all)? = members["blobs"] {
            blobs = .object(
                all.compactMapValues { entry in
                    guard case .object(let digests) = entry else { return nil }
                    return digests["sha256"] ?? digests["name"]
                })
        }
        let summary = Event.truncatedSummary(text("summary") ?? "")
        let event = Event(
            runId: run, id: number, ts: ts, endTs: whole("end_ts"),
            kind: text("kind").flatMap(EventKind.init(rawValue:)) ?? .system,
            source: source ?? .agentHook,
            trust: source == nil ? .agent : text("trust").flatMap(Trust.init(rawValue:)) ?? .agent,
            parentId: whole("parent_seq").flatMap { Int(exactly: $0) },
            toolUseId: text("tool_use_id"),
            summary: summary,
            status: text("outcome").flatMap(EventStatus.init(rawValue:)) ?? .error,
            attrs: members["attrs"], blobs: blobs, prevHash: head, hash: CanonicalEvent.hash(record)
        )
        var row = try event.databaseDictionary
        row["canonical"] = record.databaseValue
        let names = row.keys.sorted()
        try execute(
            sql:
                "INSERT INTO events (\(names.joined(separator: ", "))) VALUES (\(names.map { _ in "?" }.joined(separator: ", ")))",
            arguments: StatementArguments(names.map { row[$0] ?? DatabaseValue.null }))
        try execute(
            sql: "INSERT INTO events_fts (runId, eventId, summary, content) VALUES (?, ?, ?, '')",
            arguments: [run.rawValue, number, summary])
    }

    /// Writes the row of a run on a cluster, new or changed.
    public func savePlaceRun(_ run: Run) throws { try run.save(self) }

    /// Every run on a cluster that this Mac knows.
    public func placeRuns() throws -> [Run] { try Run.fetchAll(self) }

    public func deletePlaceRun(_ id: RunID) throws {
        for table in ["events_fts", "events"] {
            try execute(sql: "DELETE FROM \(table) WHERE runId = ?", arguments: [id.rawValue])
        }
        try execute(sql: "DELETE FROM runs WHERE id = ?", arguments: [id.rawValue])
    }
}
