import AviaryKit
import Foundation
import GRDB

// How far the trace of each run was sent, and what waits. Migration 27.

/// A row of `trace_marks`.
public struct TraceMarkRow: Sendable, Equatable {
    public var run: RunID
    public var level: String
    public var address: String
    public var sent: Int
    public var dropped: Int
    public var finished: Bool

    public init(
        run: RunID, level: String, address: String, sent: Int = 0, dropped: Int = 0,
        finished: Bool = false
    ) {
        self.run = run
        self.level = level
        self.address = address
        self.sent = sent
        self.dropped = dropped
        self.finished = finished
    }
}

extension GRDB.Database {
    public func insertTraceMark(_ mark: TraceMarkRow) throws {
        try execute(
            sql: """
                INSERT INTO trace_marks (runId, level, address, sent, dropped, finished)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                mark.run.rawValue, mark.level, mark.address, mark.sent, mark.dropped, mark.finished,
            ])
    }

    /// Changes how far a run was sent. A run that was deleted meanwhile has no row, and gets none.
    public func moveTraceMark(_ mark: TraceMarkRow) throws {
        try execute(
            sql: "UPDATE trace_marks SET sent = ?, dropped = ?, finished = ? WHERE runId = ?",
            arguments: [mark.sent, mark.dropped, mark.finished, mark.run.rawValue])
    }

    /// The marks that are not finished, the oldest run first: the ids of runs rise with time.
    public func openTraceMarks() throws -> [TraceMarkRow] {
        try Row.fetchAll(
            self, sql: "SELECT * FROM trace_marks WHERE finished = 0 ORDER BY runId"
        ).compactMap { row in
            guard let run = RunID(rawValue: row["runId"]) else { return nil }
            return TraceMarkRow(
                run: run, level: row["level"], address: row["address"], sent: row["sent"],
                dropped: row["dropped"], finished: row["finished"])
        }
    }

    /// How many events were left out, all runs together.
    public func droppedTraceEvents() throws -> Int {
        try Int.fetchOne(self, sql: "SELECT COALESCE(SUM(dropped), 0) FROM trace_marks") ?? 0
    }

    /// The call of a tool, the newest before the event `before`.
    public func toolCall(run: RunID, toolUseId: String, before: Int) throws -> Event? {
        try Event.fetchOne(
            self,
            sql: """
                SELECT * FROM events
                WHERE runId = ? AND toolUseId = ? AND id < ? AND kind = 'tool' AND status = 'running'
                ORDER BY id DESC LIMIT 1
                """, arguments: [run.rawValue, toolUseId, before])
    }
}
