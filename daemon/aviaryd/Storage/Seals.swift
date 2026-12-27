import AviaryKit
import Foundation
import GRDB

// The stored seals. A seal names the
// head of one run's chain or of the installation log, as read inside the writing transaction.
// Seals are only appended: the table's triggers refuse an update or a delete (migration 16).

/// A chain head: the hash of the last record and the number of records it covers.
public struct SealHead: Sendable, Equatable, Codable {
    public let head: String
    public let seq: Int64

    public init(head: String, seq: Int64) {
        self.head = head
        self.seq = seq
    }
}

/// One row of `seals`.
public struct StoredSeal: Sendable, Equatable {
    public let id: Int64
    public let scope: SealScope
    public let runId: String?
    public let head: String
    public let seq: Int64
    public let ts: Int64
    /// The full canonical seal.
    public let body: Data
}

/// Why a seal was not written.
public enum SealWriteError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The head asked for is not the present head of the chain.
    case notTheHead
    /// The chain has no records yet, or the run is not chained.
    case noHead
    /// The installation has no device id (a schema older than 15).
    case noDevice
    /// The records since the last seal (or, for a reseal, the whole chain) do not
    /// check: a record changed or went missing, or the last sealed record no longer gives the
    /// sealed head. The text names the fault.
    case historyChanged(String)
    /// The log does not hold the mark of the newest sealed head (`SealMarks.swift`): it was restored
    /// from an older copy, or changed. A person has to confirm it.
    case markRefused(SealMarkRefusal)

    public var description: String {
        switch self {
        case .notTheHead: "the head is not the present head of the chain"
        case .noHead: "the chain has no records"
        case .noDevice: "the installation has no device id"
        case .historyChanged(let fault): "history changed: \(fault)"
        case .markRefused(let refusal): refusal.reason
        }
    }

    /// Only a person can lift it (`SealMarks.accept`).
    public var isMarkRefusal: Bool {
        if case .markRefused = self { return true }
        return false
    }
}

/// A run that `resealAll` did not seal, and why.
public struct SealSkip: Sendable, Equatable {
    public let runId: String
    public let reason: String
}

/// What `resealAll` did.
public struct ResealResult: Sendable, Equatable {
    /// The seals written.
    public var sealed: Int
    /// The runs not sealed, with the reason.
    public var skipped: [SealSkip]
    /// Why the installation log was not sealed, or nil.
    public var installSkipped: String?
}

public enum Seals {
    /// The head of run `runId`: the hash and `seq` of its last chained event, or nil when it
    /// has none. A run whose `chainHead` column disagrees with its last event is refused, so a
    /// seal never names a head the chain does not end at.
    public static func runHead(_ runId: String, in db: GRDB.Database) throws -> SealHead? {
        guard
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT id, hash FROM events WHERE runId = ? AND canonical IS NOT NULL
                    ORDER BY id DESC LIMIT 1
                    """, arguments: [runId]),
            let hash = row["hash"] as String?
        else { return nil }
        let column = try String.fetchOne(
            db, sql: "SELECT chainHead FROM runs WHERE id = ?", arguments: [runId])
        guard column == nil || column == hash else { throw SealWriteError.notTheHead }
        return SealHead(head: hash, seq: row["id"])
    }

    /// The head of the installation log, or nil when it is empty.
    public static func installHead(in db: GRDB.Database) throws -> SealHead? {
        guard
            let row = try Row.fetchOne(
                db, sql: "SELECT id, hash FROM install_log ORDER BY id DESC LIMIT 1")
        else { return nil }
        return SealHead(head: row["hash"], seq: row["id"])
    }

    /// The head of the newest seal of run `runId` (nil: the installation log), or nil.
    public static func lastSealed(runId: String?, in db: GRDB.Database) throws -> SealHead? {
        let row =
            if let runId {
                try Row.fetchOne(
                    db,
                    sql: """
                        SELECT head, seq FROM seals WHERE runId = ? ORDER BY id DESC LIMIT 1
                        """, arguments: [runId])
            } else {
                try Row.fetchOne(
                    db,
                    sql: """
                        SELECT head, seq FROM seals WHERE scope = 'install'
                        ORDER BY id DESC LIMIT 1
                        """)
            }
        guard let row else { return nil }
        return SealHead(head: row["head"], seq: row["seq"])
    }

    /// Checks the chain before it is sealed. `whole` checks every record (a reseal);
    /// otherwise only the records after the newest seal, starting from its sealed record.
    /// Throws `historyChanged` with the fault.
    /// `after`: start from this sealed head, which the caller has checked, in place of the row of
    /// the newest seal.
    static func checkHistory(
        runId: String?, whole: Bool, after known: SealHead? = nil, in db: GRDB.Database
    ) throws {
        let after = whole ? nil : try known ?? lastSealed(runId: runId, in: db)
        if let runId {
            guard let run = RunID(rawValue: runId) else {
                throw SealWriteError.historyChanged("bad run id")
            }
            if let fault = try db.verifyEventChain(runId: run, after: after) {
                throw SealWriteError.historyChanged("run chain: \(fault)")
            }
            // A whole check also holds every earlier seal to the chain: its record must still
            // give its head.
            if whole {
                for seal in try stored(runId: runId, in: db) {
                    let hash = try String.fetchOne(
                        db,
                        sql: """
                            SELECT hash FROM events WHERE runId = ? AND id = ?
                            AND canonical IS NOT NULL
                            """, arguments: [runId, seal.seq])
                    guard hash == seal.head else {
                        throw SealWriteError.historyChanged("seal \(seal.id) no longer matches")
                    }
                }
            }
        } else {
            if let fault = try InstallLog.verify(in: db, after: after) {
                throw SealWriteError.historyChanged("installation log: \(fault)")
            }
            if whole {
                for seal in try stored(runId: nil, in: db) {
                    let hash = try String.fetchOne(
                        db, sql: "SELECT hash FROM install_log WHERE id = ?", arguments: [seal.seq])
                    guard hash == seal.head else {
                        throw SealWriteError.historyChanged("seal \(seal.id) no longer matches")
                    }
                }
            }
        }
    }

    /// Appends a seal over `head` with `keys`, under the policy of `keys` (`hybrid` unless `log.sealPolicy` says `pq`). `head` must be the
    /// present head of the chain (`runId` nil: the installation log); any other head is refused
    /// and nothing is written. Before it signs, the chain is checked: `wholeCheck`
    /// checks all of it, otherwise the records since the newest seal. The seal is verified with
    /// the keys' public halves before it is stored.
    @discardableResult
    static func append(
        runId: String?, head: SealHead, keys: SealKeys, ts: EpochMicroseconds,
        wholeCheck: Bool = false, after known: SealHead? = nil,
        claims: SealMarks.Claims? = nil, in db: GRDB.Database
    ) throws -> StoredSeal {
        // First of all: the history has to hold the newest head that was sealed, wherever the seals
        // in the database say that it ends.
        let mark = try keys.marks?.check(runId: runId, claims: claims, in: db)
        let present = try runId.map { try runHead($0, in: db) } ?? installHead(in: db)
        guard let present else {
            // A run that was sealed and now has no chained record lost its chain.
            if try lastSealed(runId: runId, in: db) != nil {
                throw SealWriteError.historyChanged("the sealed records are gone")
            }
            throw SealWriteError.noHead
        }
        guard present == head else { throw SealWriteError.notTheHead }
        try checkHistory(runId: runId, whole: wholeCheck, after: known, in: db)
        // Seals may have been taken away, or not be marked yet: the records from the mark on.
        if !wholeCheck, let mark,
            try mark.seq < (known ?? lastSealed(runId: runId, in: db))?.seq ?? 0
        {
            try checkHistory(runId: runId, whole: false, after: mark, in: db)
        }
        guard let device = try String.fetchOne(db, sql: "SELECT deviceId FROM installation")
        else { throw SealWriteError.noDevice }
        let scope: SealScope = runId == nil ? .install : .run
        let body = SealBody(
            deviceId: device, scope: scope, runId: runId, head: head.head, seq: head.seq, ts: ts,
            policy: keys.policy)
        let bytes = try Seal.make(body, signers: keys.signers)
        _ = try Seal.verify(bytes, policy: keys.policy, keys: keys.verifyingKeys)
        try db.execute(
            sql: """
                INSERT INTO seals (scope, runId, head, seq, ts, body) VALUES (?, ?, ?, ?, ?, ?)
                """,
            arguments: [scope.rawValue, runId, head.head, head.seq, ts, bytes])
        let seal = StoredSeal(
            id: db.lastInsertedRowID, scope: scope, runId: runId, head: head.head, seq: head.seq,
            ts: ts, body: bytes)
        try keys.marks?.sealed(seal, in: db)
        return seal
    }

    /// Seals the present head of run `runId`. Nil when the run has no chained event, or when
    /// `skipUnchanged` and the newest seal already covers this head.
    @discardableResult
    public static func sealRun(
        _ runId: String, keys: SealKeys, ts: EpochMicroseconds, skipUnchanged: Bool = true,
        wholeCheck: Bool = false, in db: GRDB.Database
    ) throws -> StoredSeal? {
        try sealRun(
            runId, keys: keys, ts: ts, skipUnchanged: skipUnchanged, wholeCheck: wholeCheck,
            claims: nil, in: db)
    }

    static func sealRun(
        _ runId: String, keys: SealKeys, ts: EpochMicroseconds, skipUnchanged: Bool,
        wholeCheck: Bool, claims: SealMarks.Claims?, in db: GRDB.Database
    ) throws -> StoredSeal? {
        guard let head = try runHead(runId, in: db) else {
            _ = try keys.marks?.check(runId: runId, claims: claims, in: db)
            if try lastSealed(runId: runId, in: db) != nil {
                throw SealWriteError.historyChanged("the sealed records are gone")
            }
            return nil
        }
        if skipUnchanged, try lastSealed(runId: runId, in: db) == head { return nil }
        return try append(
            runId: runId, head: head, keys: keys, ts: ts, wholeCheck: wholeCheck, claims: claims,
            in: db)
    }

    /// The head under the newest seal of the run that verifies: with `keys`, for this device and
    /// this run. It is read from the signed body; the columns beside it are anybody's.
    static func newestValid(
        runId: String, keys: SealKeys, in db: GRDB.Database
    ) throws -> SealHead? {
        let device = try String.fetchOne(db, sql: "SELECT deviceId FROM installation")
        for seal in try stored(runId: runId, in: db).reversed() {
            guard
                let body = try? Seal.verify(
                    seal.body, policy: keys.policy, keys: keys.verifyingKeys),
                body.scope == .run, body.runId == runId, body.deviceId == device
            else { continue }
            return SealHead(head: body.head, seq: body.seq)
        }
        return nil
    }

    /// A seal for a write that came after the run's end. It is made only when the
    /// newest valid seal is directly below `first`, the first record of that write, and the
    /// chain checks from the sealed record on. So what it signs beyond that seal is what this
    /// daemon has just written. Nil, with no seal, when some other record stands between.
    @discardableResult
    static func sealLate(
        _ runId: String, first: Int64, keys: SealKeys, ts: EpochMicroseconds,
        in db: GRDB.Database
    ) throws -> StoredSeal? {
        guard let head = try runHead(runId, in: db), head.seq >= first,
            let sealed = try newestValid(runId: runId, keys: keys, in: db),
            sealed.seq == first - 1
        else { return nil }
        return try append(runId: runId, head: head, keys: keys, ts: ts, after: sealed, in: db)
    }

    /// Seals the present head of the installation log. Nil when the log is empty, or when
    /// `skipUnchanged` and the newest install seal already covers this head.
    @discardableResult
    public static func sealInstall(
        keys: SealKeys, ts: EpochMicroseconds, skipUnchanged: Bool = true,
        wholeCheck: Bool = false, in db: GRDB.Database
    ) throws -> StoredSeal? {
        guard let head = try installHead(in: db) else {
            _ = try keys.marks?.check(runId: nil, in: db)
            return nil
        }
        if skipUnchanged, try lastSealed(runId: nil, in: db) == head { return nil }
        return try append(
            runId: nil, head: head, keys: keys, ts: ts, wholeCheck: wholeCheck, in: db)
    }

    /// Appends a new seal over every run head and the installation head with `keys`,
    /// after a check of the whole chain. Earlier records and seals are not touched. A
    /// run that cannot be sealed is skipped with its reason and the others go on; each seal is
    /// written in its own savepoint. A storage fault still throws.
    public static func resealAll(keys: SealKeys, ts: EpochMicroseconds, in db: GRDB.Database)
        throws -> ResealResult
    {
        let runs = try String.fetchAll(
            db,
            sql: """
                SELECT DISTINCT runId FROM events WHERE canonical IS NOT NULL
                UNION SELECT DISTINCT runId FROM seals WHERE runId IS NOT NULL ORDER BY 1
                """)
        let claims = try keys.marks?.claims(in: db)
        var result = ResealResult(sealed: 0, skipped: [], installSkipped: nil)
        for run in runs {
            do {
                var wrote = false
                try db.inSavepoint {
                    wrote =
                        try sealRun(
                            run, keys: keys, ts: ts, skipUnchanged: false, wholeCheck: true,
                            claims: claims, in: db)
                        != nil
                    return .commit
                }
                if wrote { result.sealed += 1 }
            } catch {
                if isStorageFault(error) { throw error }
                result.skipped.append(SealSkip(runId: run, reason: String(describing: error)))
            }
        }
        do {
            var wrote = false
            try db.inSavepoint {
                wrote =
                    try sealInstall(
                        keys: keys, ts: ts, skipUnchanged: false, wholeCheck: true, in: db) != nil
                return .commit
            }
            if wrote { result.sealed += 1 }
        } catch {
            if isStorageFault(error) { throw error }
            result.installSkipped = String(describing: error)
        }
        return result
    }

    /// `resealAll` with one run per transaction, so no write holds the writer for long
    /// and a stop in the middle leaves whole seals (a second call finishes). The installation
    /// log is sealed last, in its own transaction.
    public static func resealAll(
        keys: SealKeys, ts: EpochMicroseconds, database: AviaryDatabase
    ) async throws -> ResealResult {
        let runs = try await database.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT runId FROM events WHERE canonical IS NOT NULL
                    UNION SELECT DISTINCT runId FROM seals WHERE runId IS NOT NULL ORDER BY 1
                    """)
        }
        let claims = try await database.read { try keys.marks?.claims(in: $0) }
        var result = ResealResult(sealed: 0, skipped: [], installSkipped: nil)
        for run in runs {
            do {
                let wrote = try await database.write { db -> Bool in
                    var wrote = false
                    try db.inSavepoint {
                        wrote =
                            try sealRun(
                                run, keys: keys, ts: ts, skipUnchanged: false, wholeCheck: true,
                                claims: claims, in: db) != nil
                        return .commit
                    }
                    return wrote
                }
                if wrote { result.sealed += 1 }
            } catch {
                if isStorageFault(error) { throw error }
                result.skipped.append(SealSkip(runId: run, reason: String(describing: error)))
            }
        }
        do {
            let wrote = try await database.write { db -> Bool in
                var wrote = false
                try db.inSavepoint {
                    wrote =
                        try sealInstall(
                            keys: keys, ts: ts, skipUnchanged: false, wholeCheck: true, in: db)
                        != nil
                    return .commit
                }
                return wrote
            }
            if wrote { result.sealed += 1 }
        } catch {
            if isStorageFault(error) { throw error }
            result.installSkipped = String(describing: error)
        }
        return result
    }

    /// True for a fault of the storage itself (disk full, I/O, a damaged file, read only), as
    /// `RecordSink.isStorageFault` says. Such a fault may have rolled back the caller's whole
    /// transaction, so it is never swallowed.
    public static func isStorageFault(_ error: Error) -> Bool {
        StorageFault.isFault(error)
    }

    /// The summary of the "seal unavailable" event.
    public static let unavailableSummary = "Seal unavailable"

    /// A seal could not be made. Writes a `system` event `seal unavailable` with the reason
    /// in run `runId` (once per run) when it is given, and one `seal-unavailable` entry in the
    /// installation log when there is none since its last seal. Only a failed write throws.
    public static func noteUnavailable(
        runId: String?, event: Bool = true, reason: String, ts: EpochMicroseconds,
        in db: GRDB.Database
    ) throws {
        if event, let runId, let run = RunID(rawValue: runId) {
            let have =
                try Int.fetchOne(
                    db,
                    sql: """
                        SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'system'
                        AND json_extract(attrs, '$.sealUnavailable') = 1
                        """, arguments: [runId]) ?? 0
            if have == 0 {
                try db.appendEvent(
                    Event(
                        runId: run, id: 0, ts: ts, kind: .system, source: .hostVM, trust: .host,
                        summary: "\(unavailableSummary): \(reason)", status: .error,
                        attrs: .object([
                            "sealUnavailable": .bool(true), "reason": .string(reason),
                        ])))
            }
        }
        // The entry names its run and is written once for each run; an
        // entry for no run is written once since the last install seal.
        let since =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM install_log WHERE kind = 'seal-unavailable'
                    AND ((? IS NULL AND run_id IS NULL
                        AND id > COALESCE((SELECT MAX(seq) FROM seals WHERE scope = 'install'), 0))
                        OR run_id = ?)
                    """, arguments: [runId, runId]) ?? 0
        if since == 0 {
            try InstallLog.append(
                kind: .sealUnavailable, runId: runId, body: .object(["reason": .string(reason)]),
                ts: ts, in: db)
        }
    }

    /// The stored seals of one run (`runId`), or of the installation log (nil), oldest first.
    public static func stored(runId: String?, in db: GRDB.Database) throws -> [StoredSeal] {
        let rows =
            if let runId {
                try Row.fetchAll(
                    db, sql: "SELECT * FROM seals WHERE runId = ? ORDER BY id",
                    arguments: [runId])
            } else {
                try Row.fetchAll(db, sql: "SELECT * FROM seals WHERE scope = 'install' ORDER BY id")
            }
        return rows.compactMap { row in
            guard let scope = SealScope(rawValue: row["scope"]) else { return nil }
            return StoredSeal(
                id: row["id"], scope: scope, runId: row["runId"], head: row["head"],
                seq: row["seq"], ts: row["ts"], body: row["body"])
        }
    }
}
