import AviaryKit
import Foundation
import GRDB
import Synchronization

// The hash chain of each run.
// `insertEvent` calls `chainEvent` in the caller's transaction, so every event of every writer is
// chained the same way: canonical bytes (which carry the previous record's hash), `hash`,
// `prevHash`, and the run's `chainHead`, written in one INSERT.

/// The first fault of a run's chain.
public enum EventChainFault: Sendable, Equatable {
    /// The event with this `seq` should be there and is not.
    case missing(seq: Int)
    /// The event with this `seq` was changed (its bytes, its hash, its link, or a column that
    /// the record repeats).
    case changed(seq: Int)
    /// The run's `chainHead` is not the hash of its last chained event.
    case headMismatch
    /// The run is marked chained and has no chained event, or `chainHead` is set and no event
    /// has bytes: the chain was taken away.
    case chainRemoved
}

extension GRDB.Database {
    /// The result of chaining one event.
    struct Chained {
        var event: Event
        var canonical: Data
    }

    /// The device id of the installation, or nil when there is no `installation` table or
    /// row (the run is then not chained). A batch of events in one transaction asks for it once:
    /// the value is kept for that transaction only and dropped at its commit or rollback, so no
    /// value survives a schema migration or a new device id made in another transaction. Only a
    /// found value is kept, never an absence.
    func installationDevice() throws -> String? {
        let key = ObjectIdentifier(self)
        if let kept = Self.installationDevices.withLock({ $0[key] }) { return kept }
        guard try tableExists("installation"),
            let device = try String.fetchOne(self, sql: "SELECT deviceId FROM installation")
        else { return nil }
        if isInsideTransaction {
            Self.installationDevices.withLock { $0[key] = device }
            let forget: @Sendable (GRDB.Database) -> Void = { _ in
                Self.installationDevices.withLock { _ = $0.removeValue(forKey: key) }
            }
            afterNextTransaction(onCommit: forget, onRollback: forget)
        }
        return device
    }

    private static let installationDevices = Mutex<[ObjectIdentifier: String]>([:])

    /// Chains `event` (its `id` already set) into its run. Returns nil when the run is not
    /// chained: the schema is older than 15, or the run is `legacy` (its events so far
    /// have no canonical bytes and `runs.chained` is 0, so it stays unchained for good).
    ///
    /// It does not refuse an event: a field that breaks the strict rules or the size
    /// limit moves to a blob, then `blobs` moves, then `summary` and `tool_use_id` are cut.
    ///
    /// `eventId` is given only by the writer of the record vectors, whose bytes must repeat.
    func chainEvent(_ event: Event, eventId: String = UUIDv7.generate()) throws -> Chained? {
        guard let device = try installationDevice() else { return nil }
        let marked =
            try Int.fetchOne(
                self, sql: "SELECT chained FROM runs WHERE id = ?",
                arguments: [event.runId.rawValue]) ?? 1
        let previous = try Row.fetchOne(
            self,
            sql: """
                SELECT id, hash, canonical IS NOT NULL AS chained FROM events
                WHERE runId = ? AND id < ? ORDER BY id DESC LIMIT 1
                """, arguments: [event.runId.rawValue, event.id])
        // A run marked chained goes on chaining even when its previous row lost its bytes; the
        // verifier then names that row.
        if let previous, !(previous["chained"] as Bool), marked == 0 { return nil }
        let prevHash: String? = previous?["hash"]

        var digests: [String: (sha256: String, sha384: String)] = [:]
        var faults: [String: String] = [:]
        if case .object(let members)? = event.blobs {
            for case .string(let name) in members.values where ContentHash.isSHA256Hex(name) {
                switch try digest384(ofBlob: name) {
                case .digest(let sha384): digests[name] = (name, sha384)
                case .fault(let why):
                    digests[name] = (name, "")
                    faults[name] = why
                }
            }
        }
        var overflow = CanonicalEvent.Overflow()
        var bytes: Data?
        for _ in 0..<8 where bytes == nil {
            do {
                bytes = try CanonicalEvent.bytes(
                    of: event, deviceId: device, eventId: eventId, prevHash: prevHash,
                    blobDigests: digests, blobFaults: faults, overflow: overflow)
            } catch let failure as CanonicalEvent.Failure {
                guard
                    try escalate(failure, event: event, digests: digests, faults: faults, &overflow)
                else {
                    throw AviaryError(
                        .internal,
                        message: "The event cannot be written as a canonical record: \(failure)")
                }
            }
        }
        guard let bytes else {
            throw AviaryError(.internal, message: "The event record could not be made.")
        }
        var chained = event
        chained.prevHash = prevHash
        chained.hash = CanonicalEvent.hash(bytes)
        return Chained(event: chained, canonical: bytes)
    }

    /// The next step for a record that could not be made. False when nothing is left to
    /// move: only a number beyond 2^53 in `id`, `ts`, `end_ts` or `parent_seq` ends here.
    private func escalate(
        _ failure: CanonicalEvent.Failure, event: Event,
        digests: [String: (sha256: String, sha384: String)], faults: [String: String],
        _ overflow: inout CanonicalEvent.Overflow
    ) throws -> Bool {
        let attrsFree = overflow.attrsBlob == nil && !overflow.attrsOmitted
        switch failure {
        case .number(let path) where path.contains("$.attrs"):
            return try moveBrokenAttrs(event, &overflow, attrsFree: attrsFree)
        case .nullInArray:
            return try moveBrokenAttrs(event, &overflow, attrsFree: attrsFree)
        case .tooLarge:
            if attrsFree, let attrs = event.attrs {
                if let bytes = try? CanonicalEvent.attrsBytes(of: attrs),
                    let moved = try moveToBlob(bytes, runId: event.runId)
                {
                    overflow.attrsBlob = moved
                } else {
                    overflow.attrsOmitted = true
                }
                return true
            }
            if overflow.blobsBlob == nil, let blobs = event.blobs,
                let bytes = try? CanonicalEvent.blobsBytes(
                    of: blobs, blobDigests: digests, blobFaults: faults),
                let moved = try moveToBlob(bytes, runId: event.runId)
            {
                overflow.blobsBlob = moved
                return true
            }
            if !overflow.cut {
                overflow.cut = true
                return true
            }
            return false
        case .badBlobs, .number:
            // `.number` here is a member name of `blobs` that is not ASCII.
            // A `blobs` that is not a map of names to strings
            // moves as raw JSON text, so the event is still written.
            guard overflow.blobsBlob == nil, let blobs = event.blobs,
                let raw = CanonicalEvent.rawAttrsBytes(of: blobs),
                let moved = try moveToBlob(raw, runId: event.runId)
            else { return false }
            overflow.blobsBlob = moved
            return true
        default:
            return false
        }
    }

    /// `attrs` that break the strict rules move as raw JSON text (`attrs_form` = `raw`).
    private func moveBrokenAttrs(
        _ event: Event, _ overflow: inout CanonicalEvent.Overflow, attrsFree: Bool
    ) throws -> Bool {
        guard attrsFree, let attrs = event.attrs else { return false }
        if let raw = CanonicalEvent.rawAttrsBytes(of: attrs),
            let moved = try moveToBlob(raw, runId: event.runId)
        {
            overflow.attrsBlob = moved
            overflow.attrsForm = "raw"
        } else {
            overflow.attrsOmitted = true
        }
        return true
    }

    private enum BlobDigestState {
        case digest(String)
        case fault(String)
    }

    /// The SHA-384 of a blob an event names. When none is recorded (a writer that stored the
    /// blob without `BlobRefs`), the file is read and both digests are made; the SHA-384 is
    /// recorded only when the SHA-256 of the content is the blob's name. Otherwise the record
    /// carries a `fault` for the entry.
    private func digest384(ofBlob sha256: String) throws -> BlobDigestState {
        if let known = try blobDigest(sha256: sha256) { return .digest(known) }
        guard let store = chainBlobStore() else { return .fault("no-store") }
        guard (try? store.contains(hash: sha256)) == true else { return .fault("missing") }
        guard let data = try? store.get(hash: sha256) else { return .fault("unreadable") }
        guard ContentHash.sha256Hex(data) == sha256 else { return .fault("digest-mismatch") }
        let digest = BlobDigests.sha384Hex(data)
        try recordBlobDigest(sha256: sha256, sha384: digest)
        return .digest(digest)
    }

    /// The blob store of this database's data folder: the folder of the database file. Nil for
    /// a database with no file (in memory), which has no blobs either.
    private func chainBlobStore() -> BlobStore? {
        guard let file = try? Row.fetchOne(self, sql: "PRAGMA database_list")?["file"] as String?,
            !file.isEmpty,
            let folder = try? DataFolder.openReadOnly(
                root: URL(fileURLWithPath: file).deletingLastPathComponent())
        else { return nil }
        return BlobStore(folder: folder)
    }

    /// Stores `data` as a blob of the run and returns both digests, or nil when no store is
    /// open. A file this call made is removed when the transaction rolls back.
    private func moveToBlob(_ data: Data, runId: RunID) throws -> CanonicalEvent.BlobPair? {
        guard let store = chainBlobStore() else { return nil }
        let stored = try store.putBeforeCommit(data)
        if stored.created {
            let hash = stored.hash
            afterNextTransaction(
                onCommit: { _ in }, onRollback: { _ in _ = try? store.delete(hash: hash) })
        }
        let sha384 = BlobDigests.sha384Hex(data)
        try execute(
            sql: "INSERT OR IGNORE INTO blob_refs (sha, runId) VALUES (?, ?)",
            arguments: [stored.hash, runId.rawValue])
        try recordBlobDigest(sha256: stored.hash, sha384: sha384)
        return CanonicalEvent.BlobPair(sha256: stored.hash, sha384: sha384)
    }

    /// Writes a chained event, its canonical bytes included, in one INSERT, and moves the run's
    /// `chainHead`. One INSERT lets the triggers of migration 15 refuse a chained run's event
    /// that has no bytes.
    func insertChained(_ chained: Chained) throws {
        let event = chained.event
        try execute(
            sql: """
                INSERT INTO events (runId, id, ts, endTs, kind, source, trust, parentId, toolUseId,
                    summary, status, attrs, blobs, prevHash, hash, canonical)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                event.runId.rawValue, event.id, event.ts, event.endTs, event.kind.rawValue,
                event.source.rawValue, event.trust.rawValue, event.parentId, event.toolUseId,
                event.summary, event.status.rawValue, try StoredColumn.json(event.attrs),
                try StoredColumn.json(event.blobs), event.prevHash, event.hash, chained.canonical,
            ])
        try execute(
            sql: "UPDATE runs SET chainHead = ? WHERE id = ?",
            arguments: [event.hash, event.runId.rawValue])
    }

    /// Walks the chain of one run and returns the first fault, or nil. The walk hashes the
    /// stored bytes and never serialises again. Each record's own `prev_hash` must be the
    /// hash of the record before, and every column the record repeats must agree with
    /// it. A run marked chained must have bytes in every event; a `legacy` run is not checked.
    /// A run with a seal counts as chained whatever `runs.chained` says,
    /// so clearing the mark does not turn a sealed run into a legacy one.
    ///
    /// `sealed`: check only the records after this sealed head. The record at its `seq`
    /// must still have bytes that hash to the sealed head, and the walk goes on from there.
    public func verifyEventChain(runId: RunID, after sealed: SealHead? = nil) throws
        -> EventChainFault?
    {
        let marked =
            try Int.fetchOne(
                self, sql: "SELECT chained FROM runs WHERE id = ?", arguments: [runId.rawValue])
            ?? 0
        let sealedRun = try sealed != nil || hasSeal(runId: runId)
        let chained = marked == 1 || sealedRun
        var previousId: Int?
        var previousHash: String?
        if let sealed {
            let row = try Row.fetchOne(
                self, sql: "SELECT hash, canonical FROM events WHERE runId = ? AND id = ?",
                arguments: [runId.rawValue, sealed.seq])
            guard let row else { return .missing(seq: Int(sealed.seq)) }
            guard let bytes: Data = row["canonical"], CanonicalEvent.hash(bytes) == sealed.head,
                (row["hash"] as String?) == sealed.head
            else { return .changed(seq: Int(sealed.seq)) }
            previousId = Int(sealed.seq)
            previousHash = sealed.head
        }
        let filter = chained ? "" : "AND canonical IS NOT NULL"
        let rows = try Row.fetchCursor(
            self,
            sql: """
                SELECT * FROM events WHERE runId = ? AND id > ? \(filter)
                ORDER BY id
                """, arguments: [runId.rawValue, previousId ?? 0])
        while let row = try rows.next() {
            let seq: Int = row["id"]
            if let previousId, seq != previousId + 1 { return .missing(seq: previousId + 1) }
            if previousId == nil, seq != 1 { return .missing(seq: 1) }
            guard let bytes: Data = row["canonical"] else { return .changed(seq: seq) }
            let hash: String? = row["hash"]
            if CanonicalEvent.hash(bytes) != hash { return .changed(seq: seq) }
            guard let record = CanonicalEvent.members(of: bytes),
                record["prev_hash"] == previousHash.map({ JSONValue.string($0) }),
                (row["prevHash"] as String?) == previousHash,
                let event = try? Event(row: row),
                CanonicalEvent.mismatch(of: event, in: bytes) == nil
            else { return .changed(seq: seq) }
            previousId = seq
            previousHash = hash
        }
        let head = try String.fetchOne(
            self, sql: "SELECT chainHead FROM runs WHERE id = ?", arguments: [runId.rawValue])
        guard previousId != nil else {
            return head == nil && !sealedRun ? nil : .chainRemoved
        }
        if head != previousHash { return .headMismatch }
        return nil
    }

    /// The keys a `run-head` entry and a `tombstone` add to their body, read in the
    /// caller's transaction: `chainHead` (the run's head) and `headSeq` (the id of the event it
    /// is the hash of). A legacy run (`runs.chained` is 0) or one with no chained event gets
    /// `legacy` and neither key.
    func chainHeadMembers(runId: String) throws -> [String: JSONValue] {
        let row = try Row.fetchOne(
            self, sql: "SELECT chained, chainHead FROM runs WHERE id = ?", arguments: [runId])
        guard let row, (row["chained"] as Int?) == 1, let head: String = row["chainHead"],
            let seq = try Int.fetchOne(
                self,
                sql: """
                    SELECT id FROM events WHERE runId = ? AND hash = ? AND canonical IS NOT NULL
                    ORDER BY id DESC LIMIT 1
                    """, arguments: [runId, head])
        else { return ["legacy": .bool(true)] }
        return ["chainHead": .string(head), "headSeq": .number(Double(seq))]
    }

    /// True when the run has at least one seal (migration 16).
    private func hasSeal(runId: RunID) throws -> Bool {
        guard try tableExists("seals") else { return false }
        return try Bool.fetchOne(
            self, sql: "SELECT EXISTS (SELECT 1 FROM seals WHERE runId = ?)",
            arguments: [runId.rawValue]) ?? false
    }
}
