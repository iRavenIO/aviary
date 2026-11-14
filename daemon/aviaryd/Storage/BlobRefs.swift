import AviaryKit
import Foundation
import GRDB

/// The reference side of the blob store (spec 13.10 `blob_refs`, 13.11): a row (sha, runId)
/// says a run uses a blob, and a blob is deleted when no reference is left.
///
/// Every change runs on the database's single writer, and a blob file is deleted while the
/// writer is still held, so a reference added at the same time can never point at a blob that
/// is about to go. Add references through this type, never by writing `blob_refs` directly.
public struct BlobRefs: Sendable {
    public let database: AviaryDatabase
    public let store: BlobStore

    public init(database: AviaryDatabase, store: BlobStore) {
        self.database = database
        self.store = store
    }

    /// Stores `data` and records that `runId` uses it. Returns the blob's hash.
    @discardableResult
    public func store(_ data: Data, for runId: RunID) async throws -> String {
        let store = self.store
        return try await database.pool.write { db in
            let hash = try store.put(data)
            try Self.insert(db, hash: hash, runId: runId)
            return hash
        }
    }

    /// Records that `runId` uses the blob `hash`, which must already be stored.
    public func add(_ hash: String, for runId: RunID) async throws {
        let store = self.store
        try await database.pool.write { db in
            guard try store.contains(hash: hash) else {
                throw AviaryError(.notFound, message: "No blob \(hash) to reference.")
            }
            try Self.insert(db, hash: hash, runId: runId)
        }
    }

    /// Removes the reference of `runId` to `hash`, and deletes the blob when it was the last.
    /// Returns true when the blob file was deleted.
    @discardableResult
    public func remove(_ hash: String, for runId: RunID) async throws -> Bool {
        guard ContentHash.isSHA256Hex(hash) else {
            throw AviaryError(.invalidState, message: "\"\(hash)\" is not a blob hash.")
        }
        return try await removeAndCollect(
            sql: "DELETE FROM blob_refs WHERE sha = ? AND runId = ? RETURNING sha",
            arguments: [hash, runId.rawValue]
        ).contains(hash)
    }

    /// Removes every reference of `runId`, and deletes each blob that has none left.
    /// Returns the hashes of the deleted blob files.
    @discardableResult
    public func removeAll(for runId: RunID) async throws -> Set<String> {
        try await removeAndCollect(
            sql: "DELETE FROM blob_refs WHERE runId = ? RETURNING sha",
            arguments: [runId.rawValue])
    }

    /// Deletes the blob when nothing references it, for callers that dropped another kind of
    /// reference (a build log, when its `image_builds` row goes). Returns true when deleted.
    @discardableResult
    public func deleteIfUnreferenced(_ hash: String) async throws -> Bool {
        let store = self.store
        return try await database.pool.writeWithoutTransaction { db in
            guard try Self.isUnreferenced(db, hash: hash) else { return false }
            return try store.delete(hash: hash)
        }
    }

    /// The number of `blob_refs` rows for `hash`.
    public func referenceCount(_ hash: String) async throws -> Int {
        try await database.pool.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM blob_refs WHERE sha = ?", arguments: [hash]) ?? 0
        }
    }

    /// Deletes the rows in one transaction, commits, then deletes the blob files left without
    /// a reference while still holding the writer.
    private func removeAndCollect(
        sql: String, arguments: StatementArguments
    ) async throws -> Set<String> {
        let store = self.store
        return try await database.pool.writeWithoutTransaction { db in
            var candidates = Set<String>()
            try db.inTransaction {
                candidates = Set(try String.fetchAll(db, sql: sql, arguments: arguments))
                return .commit
            }
            var deleted = Set<String>()
            for hash in candidates.sorted() where try Self.isUnreferenced(db, hash: hash) {
                if try store.delete(hash: hash) { deleted.insert(hash) }
            }
            return deleted
        }
    }

    private static func insert(_ db: GRDB.Database, hash: String, runId: RunID) throws {
        guard ContentHash.isSHA256Hex(hash) else {
            throw AviaryError(.invalidState, message: "\"\(hash)\" is not a blob hash.")
        }
        try db.execute(
            sql: "INSERT OR IGNORE INTO blob_refs (sha, runId) VALUES (?, ?)",
            arguments: [hash, runId.rawValue])
    }

    /// True when no `blob_refs` row and no build log points at the blob.
    static func isUnreferenced(_ db: GRDB.Database, hash: String) throws -> Bool {
        let refs =
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM blob_refs WHERE sha = ?", arguments: [hash]) ?? 0
        // Spec is silent: build logs are blobs (13.9) but have no run, so they have no
        // blob_refs row (13.11 gap). A hash in image_builds.logBlob counts as a reference, and
        // the log goes when its build row goes (13.12).
        let logs =
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM image_builds WHERE logBlob = ?", arguments: [hash])
            ?? 0
        return refs == 0 && logs == 0
    }
}
