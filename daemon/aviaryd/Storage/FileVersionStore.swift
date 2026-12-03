import AviaryKit
import Foundation
import GRDB

/// What the watcher saw about a change, which the final files alone can't tell.
public struct FileEventHints: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// The file system said the path was created.
    public static let created = FileEventHints(rawValue: 1)
    /// The file system said the path was removed.
    public static let removed = FileEventHints(rawValue: 2)
}

/// The kind of one version (E70).
public enum FileVersionOp: String, Sendable, Equatable {
    case create, change, delete
}

/// One row of `file_versions`.
public struct FileVersion: Sendable, Equatable {
    public let runId: RunID
    public let path: String
    public let seq: Int
    public let ts: EpochMicroseconds
    public let op: FileVersionOp
    /// The SHA-256 of the content, nil for a delete.
    public let hash: String?
    public let size: Int64
    /// True when the content is in the blob store.
    public let stored: Bool
}

/// The result of `FileVersionStore.record`.
public enum FileVersionOutcome: Sendable, Equatable {
    case recorded(FileVersion)
    /// The content equals the latest version, or a delete of a path that is already gone.
    case unchanged
    /// The run is at a limit. The first time, one `gap` event was written. Nothing is recorded.
    case limitReached
}

/// The runs whose history has stopped, shared by every copy of one store. Checked before any
/// database work, so a run at its limit costs a lock and a set lookup per change (review M2, M3).
final class StoppedRuns: @unchecked Sendable {
    private let lock = NSLock()
    private var runs = Set<RunID>()
    func contains(_ run: RunID) -> Bool { lock.withLock { runs.contains(run) } }
    func insert(_ run: RunID) { lock.withLock { _ = runs.insert(run) } }
    func remove(_ run: RunID) { lock.withLock { _ = runs.remove(run) } }
}

/// The versions of the files in a run's workspace (ruling E70). One call to `record` writes the
/// row, the blob and its reference, and the host event in one transaction.
public struct FileVersionStore: Sendable {
    /// The most versions of one run.
    public static let maxVersions = 5_000
    /// The most blob bytes of one run.
    public static let maxStoredBytes: Int64 = 256 * 1024 * 1024
    /// The text a version may keep in the blob store.
    public static let maxStoredFileBytes = 1024 * 1024
    /// The longest path that is recorded, in bytes.
    public static let maxPathBytes = 4096

    public let database: AviaryDatabase
    public let blobs: BlobStore
    private let maxVersions: Int
    private let maxStoredBytes: Int64
    private let stopped = StoppedRuns()

    /// `maxVersions` and `maxStoredBytes` are for tests; the defaults are the rulings' limits.
    public init(
        database: AviaryDatabase, blobs: BlobStore,
        maxVersions: Int = FileVersionStore.maxVersions,
        maxStoredBytes: Int64 = FileVersionStore.maxStoredBytes
    ) {
        self.database = database
        self.blobs = blobs
        self.maxVersions = maxVersions
        self.maxStoredBytes = maxStoredBytes
    }

    /// Records what was seen at `path` (relative to the workspace, `/` separated).
    ///
    /// `data` is the content to keep, for text up to 1 MiB; nil keeps the hash and size only.
    /// `hash` and `size` are those of the file. `hash == nil` means the path is gone.
    /// A path that is empty, absolute, holds `..` or an empty part, or is too long is refused.
    @discardableResult
    public func record(
        runId: RunID, path: String, ts: EpochMicroseconds, hash: String?, size: Int64,
        data: Data?, hints: FileEventHints = []
    ) async throws -> FileVersionOutcome {
        guard Self.isValid(path: path) else {
            throw AviaryError(.invalidState, message: "Not a workspace path: \"\(path)\".")
        }
        if let hash, !ContentHash.isSHA256Hex(hash) {
            throw AviaryError(.invalidState, message: "\"\(hash)\" is not a content hash.")
        }
        if let data {
            guard let hash, data.count <= Self.maxStoredFileBytes, Int64(data.count) == size,
                ContentHash.sha256Hex(data) == hash
            else {
                throw AviaryError(.invalidState, message: "The content does not match its hash.")
            }
        }
        // After the gap event nothing more is recorded for the run (E70), and nothing is read
        // or written to the database to find that out.
        if stopped.contains(runId) { return .limitReached }
        let store = blobs
        let maxVersions = self.maxVersions
        let maxStoredBytes = self.maxStoredBytes
        let stopped = self.stopped
        return try await database.pool.write { db in
            let latest = try Self.latest(db, runId: runId, path: path)
            let op: FileVersionOp
            if let hash {
                if let latest, latest.op != .delete {
                    if latest.hash == hash { return .unchanged }
                    op = .change
                } else if latest != nil {
                    op = .create
                } else {
                    op = hints.contains(.created) ? .create : .change
                }
            } else {
                if let latest {
                    if latest.op == .delete { return .unchanged }
                } else if !hints.contains(.removed) || hints.contains(.created) {
                    // A path never seen that is gone: only a plain removal is a delete.
                    return .unchanged
                }
                op = .delete
            }

            let totals = try Row.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) AS n, COALESCE(SUM(CASE WHEN stored = 1 THEN size END), 0)
                        AS bytes FROM file_versions WHERE runId = ?
                    """, arguments: [runId.rawValue])
            let count: Int = totals?["n"] ?? 0
            let bytes: Int64 = totals?["bytes"] ?? 0
            let keep = data.map { Int64($0.count) } ?? 0
            if count >= maxVersions || bytes + keep > maxStoredBytes {
                try Self.writeGapOnce(
                    db, runId: runId, ts: ts,
                    summary: "File history stopped: the limit for this run was reached",
                    attrs: ["versions": "\(count)", "storedBytes": "\(bytes)"])
                stopped.insert(runId)
                return .limitReached
            }

            if let data {
                let stored = try store.put(data)
                // The reference is added in the same write as the blob, as `BlobRefs` does.
                try db.execute(
                    sql: "INSERT OR IGNORE INTO blob_refs (sha, runId) VALUES (?, ?)",
                    arguments: [stored, runId.rawValue])
            }
            let seq = (latest?.seq ?? 0) + 1
            let version = FileVersion(
                runId: runId, path: path, seq: seq, ts: ts, op: op, hash: hash,
                size: hash == nil ? 0 : size, stored: data != nil)
            try db.execute(
                sql: """
                    INSERT INTO file_versions (runId, path, seq, ts, op, hash, size, stored)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    runId.rawValue, path, seq, ts, op.rawValue, hash, version.size,
                    data == nil ? 0 : 1,
                ])
            try db.appendEvent(
                Event(
                    runId: runId, id: 0, ts: ts, kind: .file, source: .hostShare, trust: .host,
                    summary: "\(op.rawValue) \(Self.printable(path))", status: .ok,
                    attrs: .object([
                        "op": .string(op.rawValue), "path": .string(path),
                        "seq": .string("\(seq)"),
                    ])))
            return .recorded(version)
        }
    }

    /// Stops the history of the run with one `gap` event: later calls to `record` write
    /// nothing. For a watcher that had to drop changes.
    public func stop(runId: RunID, ts: EpochMicroseconds, reason: String) async throws {
        guard !stopped.contains(runId) else { return }
        stopped.insert(runId)
        try await database.pool.write { db in
            try Self.writeGapOnce(
                db, runId: runId, ts: ts, summary: "File history stopped: \(reason)", attrs: [:])
        }
    }

    /// Removes the versions of the run and the blobs only they kept (review M4). Safe to repeat.
    public func removeRun(_ runId: RunID) async throws {
        let hashes = try await database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT DISTINCT hash FROM file_versions WHERE runId = ? AND stored = 1",
                arguments: [runId.rawValue])
        }
        let refs = BlobRefs(database: database, store: blobs)
        for hash in hashes where ContentHash.isSHA256Hex(hash) {
            try await refs.remove(hash, for: runId)
        }
        try await database.pool.write { db in
            try db.execute(
                sql: "DELETE FROM file_versions WHERE runId = ?", arguments: [runId.rawValue])
        }
        stopped.remove(runId)
    }

    /// The versions of `path` (or of every path when nil) of the run, oldest first.
    public func versions(runId: RunID, path: String? = nil) async throws -> [FileVersion] {
        try await database.read { db in
            let rows: [Row]
            if let path {
                rows = try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM file_versions WHERE runId = ? AND path = ? ORDER BY seq",
                    arguments: [runId.rawValue, path])
            } else {
                rows = try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM file_versions WHERE runId = ? ORDER BY ts, path, seq",
                    arguments: [runId.rawValue])
            }
            return rows.compactMap { Self.version(from: $0) }
        }
    }

    /// The content of the version, or nil when only the hash was kept.
    public func content(of version: FileVersion) throws -> Data? {
        guard version.stored, let hash = version.hash else { return nil }
        return try blobs.get(hash: hash)
    }

    // MARK: Internals

    /// A guest's path in a summary or a log line: control and bidirectional format characters
    /// become `?`, so a name can't forge a line or reorder the text around it (review L6).
    public static func printable(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(512) {
            let v = scalar.value
            let bad =
                v < 0x20 || (0x7F...0x9F).contains(v) || (0x200B...0x200F).contains(v)
                || (0x2028...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0xFEFF
            out.append(bad ? "?" : scalar)
        }
        return String(out)
    }

    /// True for a path that `record` accepts: relative, no NUL, no empty, `.` or `..` part.
    public static func isValid(path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= maxPathBytes, !path.hasPrefix("/"),
            !path.utf8.contains(0)
        else { return false }
        // By byte, not by `Character`, so a `/` joined to a neighbour is still a separator.
        return !path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8) }
    }

    private static func latest(
        _ db: GRDB.Database, runId: RunID, path: String
    ) throws -> FileVersion? {
        try Row.fetchOne(
            db,
            sql:
                "SELECT * FROM file_versions WHERE runId = ? AND path = ? ORDER BY seq DESC LIMIT 1",
            arguments: [runId.rawValue, path]
        ).flatMap { version(from: $0) }
    }

    private static func version(from row: Row) -> FileVersion? {
        guard let op = FileVersionOp(rawValue: row["op"] as String),
            let runId = RunID(rawValue: row["runId"] as String)
        else { return nil }
        return FileVersion(
            runId: runId, path: row["path"], seq: row["seq"],
            ts: row["ts"], op: op, hash: row["hash"], size: row["size"],
            stored: (row["stored"] as Int) == 1)
    }

    private static func writeGapOnce(
        _ db: GRDB.Database, runId: RunID, ts: EpochMicroseconds, summary: String,
        attrs: [String: String]
    ) throws {
        let existing =
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'gap' AND source = ?",
                arguments: [runId.rawValue, EventSource.hostShare.rawValue]) ?? 0
        guard existing == 0 else { return }
        try db.appendEvent(
            Event(
                runId: runId, id: 0, ts: ts, kind: .gap, source: .hostShare, trust: .host,
                summary: summary, status: .ok,
                attrs: .object(attrs.mapValues { .string($0) })))
    }
}
