import AviaryKit
import Foundation
import GRDB

// What `aviary verify` and `aviary run export` read for one run:
// the stored bytes and hash of each record with its columns, the seals, and the installation
// log. Read only.

/// The inputs of the verifier for one run, as the database holds them.
public struct RunExportData: Sendable {
    public var deviceId: String
    public var live: Bool
    public var records: [ExportRecord]
    public var seals: [Data]
    public var installLog: [ExportInstallEntry]
    public var existingRuns: [String]
}

extension GRDB.Database {
    /// Everything the verifier reads. `runId` nil gives no records and no run seals. Throws
    /// `notFound` for a run that does not exist.
    public func runExportData(runId: String?) throws -> RunExportData {
        let device =
            try String.fetchOne(self, sql: "SELECT deviceId FROM installation") ?? ""
        let existing = try String.fetchAll(self, sql: "SELECT id FROM runs ORDER BY id")
        var records: [ExportRecord] = []
        var seals: [Data] = []
        var live = false
        if let runId {
            let state = try String.fetchOne(
                self, sql: "SELECT state FROM runs WHERE id = ?", arguments: [runId])
            if state == nil {
                // A deleted run is read through its tombstone and its kept seals.
                let deleted =
                    try Bool.fetchOne(
                        self,
                        sql: """
                            SELECT EXISTS (SELECT 1 FROM install_log
                            WHERE kind = 'tombstone' AND run_id = ?)
                            """, arguments: [runId]) ?? false
                guard deleted else {
                    throw AviaryError(.notFound, message: "The run \(runId) does not exist.")
                }
            }
            live = state.map { RunDelete.isLive($0) } ?? false
            let rows = try Row.fetchCursor(
                self, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                arguments: [runId])
            while let row = try rows.next() {
                let event = try Event(row: row)
                records.append(
                    ExportRecord(
                        bytes: row["canonical"], hash: row["hash"], columns: event))
            }
            seals = try Seals.stored(runId: runId, in: self).map(\.body)
        }
        seals += try Seals.stored(runId: nil, in: self).map(\.body)
        let entries = try Row.fetchAll(self, sql: "SELECT * FROM install_log ORDER BY id").map {
            row in
            ExportInstallEntry(
                id: row["id"], kind: row["kind"], runId: row["run_id"], ts: row["ts"],
                body: row["body"], hash: row["hash"], prevHash: row["prev_hash"])
        }
        return RunExportData(
            deviceId: device, live: live, records: records, seals: seals, installLog: entries,
            existingRuns: existing)
    }
}
