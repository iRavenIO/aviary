import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// The answers "always for this project" about the keys of the person.
extension CredentialStore {
    /// Keeps that the runs of `project` may use the key of `slot` on `host` without a question.
    public func allow(slot: String, project: String, host: String) async throws {
        try await grants.write { db in
            // A key that was removed while the person read keeps no answer.
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO key_grants (slot, projectId, host, createdAt)
                    SELECT id, ?, ?, ? FROM credentials WHERE id = ?
                    """,
                arguments: [
                    project, host, EpochMicroseconds(Date().timeIntervalSince1970 * 1_000_000),
                    slot,
                ])
        }
    }

    /// The allowed hosts of `project`, by slot.
    public func allowedHosts(project: String) async throws -> [String: Set<String>] {
        try await grants.read { db in
            var out: [String: Set<String>] = [:]
            let rows = try Row.fetchAll(
                db, sql: "SELECT slot, host FROM key_grants WHERE projectId = ?",
                arguments: [project])
            for row in rows { out[row["slot"], default: []].insert(row["host"]) }
            return out
        }
    }

    static func forgetGrants(_ db: Database, slot: SlotName) throws {
        try db.execute(
            sql: "DELETE FROM key_grants WHERE slot = ?", arguments: [slot.rawValue])
    }
}
