import AviaryKit
import CryptoKit
import Foundation
import GRDB

// The installation-level log. One chain of entries for the
// whole data folder: a head for each run that ended, a tombstone for each deleted run, the making
// and retiring of keys, and the losses that belong to no run.

/// The kinds of an `install_log` entry.
public enum InstallLogKind: String, Sendable, CaseIterable {
    case runHead = "run-head"
    case tombstone
    case keyMade = "key-made"
    case keyRetired = "key-retired"
    case loss
    /// A seal could not be made (migration 16).
    case sealUnavailable = "seal-unavailable"
    /// A run was exported to a file (migration 17).
    case export
    /// The policy the daemon reads changed, or went away (migration 18).
    case policy
    /// Migration 21: the first mark of the newest sealed head was taken, over the log as it
    /// was then.
    case markMade = "mark-made"
    /// Migration 21: a person accepted an older log after a restore.
    case restoreAccepted = "restore-accepted"
    /// Migration 23: the lock before the actions that need a password was opened or closed, or its
    /// minutes were changed.
    case lock
}

/// One stored entry.
public struct InstallLogEntry: Sendable, Equatable {
    public let id: Int
    public let kind: InstallLogKind
    public let runId: String?
    public let ts: EpochMicroseconds
    public let body: Data
    public let hash: String
    public let prevHash: String
}

/// The first fault the walk of the chain finds.
public enum InstallLogFault: Sendable, Equatable {
    /// The row with this id should be there and is not (the ids are a gap).
    case missing(id: Int)
    /// The row with this id was changed: its hash does not match its body, or its `prev_hash`
    /// is not the hash of the row before.
    case changed(id: Int)
}

public enum InstallLog {
    /// The `prev_hash` of the first entry: 48 zero bytes.
    public static let genesis = "sha384:" + String(repeating: "0", count: 96)

    /// `sha384:<hex>` of `0x00 || body`.
    public static func hash(of body: Data) -> String {
        var input = Data([0x00])
        input.append(body)
        return "sha384:" + SHA384.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    /// Appends one entry inside the caller's write transaction and returns it. The body is made
    /// canonical (`CanonicalJSON`). Writes of one database are serial, so the previous row read
    /// here is the last one.
    @discardableResult
    public static func append(
        kind: InstallLogKind, runId: String?, body: JSONValue,
        ts: EpochMicroseconds = Date().epochMicroseconds, in db: GRDB.Database
    ) throws -> InstallLogEntry {
        // Kind, run_id (when present) and ts go inside the hashed body; the columns are
        // copies that `verify` checks against it. The caller's body must be an object.
        guard case .object(var members) = body else {
            throw DatabaseError(message: "install log body is not a JSON object")
        }
        members["kind"] = .string(kind.rawValue)
        members["ts"] = .number(Double(ts))
        if let runId { members["run_id"] = .string(runId) } else { members["run_id"] = nil }
        // The body carries the link, so the hash covers it. The first entry has none.
        let last = try String.fetchOne(
            db, sql: "SELECT hash FROM install_log ORDER BY id DESC LIMIT 1")
        if let last { members["prev_hash"] = .string(last) } else { members["prev_hash"] = nil }
        let previous = last ?? genesis
        let bytes: Data
        do { bytes = try CanonicalJSON.encode(.object(members)) } catch {
            throw DatabaseError(message: "install log body is not canonical JSON: \(error.message)")
        }
        let digest = hash(of: bytes)
        try db.execute(
            sql: """
                INSERT INTO install_log (kind, run_id, ts, body, hash, prev_hash)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: [kind.rawValue, runId, Int64(ts), bytes, digest, previous])
        return InstallLogEntry(
            id: Int(db.lastInsertedRowID), kind: kind, runId: runId, ts: ts, body: bytes,
            hash: digest, prevHash: previous)
    }

    /// Appends a `run-head` entry for a run that ended, once: a second call for the same run
    /// writes nothing and returns nil. The body holds the run's id, its state, the times, the
    /// number of events and whether the end marker is there.
    @discardableResult
    public static func appendRunHead(
        runId: String, state: String, startedAt: EpochMicroseconds?, endedAt: EpochMicroseconds?,
        in db: GRDB.Database
    ) throws -> InstallLogEntry? {
        let have =
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM install_log WHERE kind = 'run-head' AND run_id = ?",
                arguments: [runId]) ?? 0
        guard have == 0 else { return nil }
        let count =
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM events WHERE runId = ?", arguments: [runId]) ?? 0
        let ended =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'lifecycle'
                    AND json_extract(attrs, '$.marker') = 'end'
                    """, arguments: [runId]) ?? 0
        var body: [String: JSONValue] = [
            "runId": .string(runId), "state": .string(state),
            "eventCount": .number(Double(count)), "ended": .bool(ended > 0),
        ]
        // The run's chain head, read in this transaction.
        for (key, value) in try db.chainHeadMembers(runId: runId) { body[key] = value }
        if let startedAt { body["startedAt"] = .number(Double(startedAt)) }
        if let endedAt { body["endedAt"] = .number(Double(endedAt)) }
        return try append(
            kind: .runHead, runId: runId, body: .object(body),
            ts: endedAt ?? Date().epochMicroseconds, in: db)
    }

    /// Walks the chain from the first row and returns the first fault, or nil when it holds.
    /// Ids must run 1, 2, 3 with no gap; each hash must match its body; each `prev_hash` must be
    /// the hash of the row before (the genesis for the first).
    ///
    /// The `kind`, `run_id` and `ts` columns must equal their copies in the body. A
    /// removed last row leaves no gap and is found only once the head is sealed.
    ///
    /// `sealed`: check only the entries after this sealed head. The entry at its `seq`
    /// must still have a body that hashes to the sealed head.
    ///
    /// An entry's body carries `prev_hash`, which must equal the column. Entries written
    /// before that (the 0.5.4 preview) have none; they are accepted only before the first entry
    /// that has one, and their link is checked by the column alone.
    public static func verify(in db: GRDB.Database, after sealed: SealHead? = nil) throws
        -> InstallLogFault?
    {
        var expectedId = 1
        var previous = genesis
        var linked = false
        if let sealed {
            let row = try Row.fetchOne(
                db, sql: "SELECT body, hash FROM install_log WHERE id = ?",
                arguments: [sealed.seq])
            guard let row else { return .missing(id: Int(sealed.seq)) }
            guard hash(of: row["body"]) == sealed.head, (row["hash"] as String) == sealed.head
            else { return .changed(id: Int(sealed.seq)) }
            expectedId = Int(sealed.seq) + 1
            previous = sealed.head
            linked = InstallLogBody(row["body"] as Data)?.prevHash != nil
        }
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT id, kind, run_id, ts, body, hash, prev_hash FROM install_log WHERE id >= ?
                ORDER BY id
                """, arguments: [expectedId])
        while let row = try rows.next() {
            let id: Int = row["id"]
            if id != expectedId { return .missing(id: expectedId) }
            let body: Data = row["body"]
            let stored: String = row["hash"]
            let prev: String = row["prev_hash"]
            if hash(of: body) != stored || prev != previous { return .changed(id: id) }
            // The reader the verifier uses, so nothing is sealed here that it would refuse.
            guard let read = InstallLogBody(body),
                read.agrees(kind: row["kind"], runId: row["run_id"], ts: row["ts"])
            else {
                return .changed(id: id)
            }
            if let link = read.prevHash {
                guard InstallLogBody.same(link, prev) else { return .changed(id: id) }
                linked = true
            } else if linked {
                return .changed(id: id)
            }
            previous = stored
            expectedId += 1
        }
        return nil
    }

    /// The entries in order, for tests and for the reader of the log.
    public static func entries(in db: GRDB.Database) throws -> [InstallLogEntry] {
        try Row.fetchAll(db, sql: "SELECT * FROM install_log ORDER BY id").map { row in
            InstallLogEntry(
                id: row["id"], kind: InstallLogKind(rawValue: row["kind"]) ?? .loss,
                runId: row["run_id"], ts: row["ts"],
                body: row["body"], hash: row["hash"], prevHash: row["prev_hash"])
        }
    }
}

extension GRDB.Database {
    /// The ids of runs that have a start marker, no end marker, and are not in `live`:
    /// "not ended". A run killed mid-way is one. Runs from before the markers have no start
    /// marker and are not named.
    public func runsNotEnded(live: Set<String>) throws -> [String] {
        let ids = try String.fetchAll(
            self,
            sql: """
                SELECT s.runId FROM events s
                WHERE s.kind = 'lifecycle' AND json_extract(s.attrs, '$.marker') = 'start'
                AND NOT EXISTS (
                    SELECT 1 FROM events e WHERE e.runId = s.runId AND e.kind = 'lifecycle'
                    AND json_extract(e.attrs, '$.marker') = 'end')
                ORDER BY s.runId
                """)
        return ids.filter { !live.contains($0) }
    }
}
