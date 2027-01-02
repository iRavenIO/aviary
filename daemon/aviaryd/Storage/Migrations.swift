import AviaryKit
import Foundation
import GRDB

/// One numbered migration: the SQL that takes the database from `version - 1` to `version`.
public struct Migration: Sendable, Equatable {
    public let version: Int
    public let sql: String

    public init(version: Int, sql: String) {
        self.version = version
        self.sql = sql
    }
}

/// The numbered migrations. The schema version lives in `PRAGMA user_version`,
/// not in a migrations table of GRDB's: GRDB runs each step, `user_version` says where the
/// database is.
///
/// No migration from schemas older than v1. Migration 2 adds
/// two columns to `credentials`. Migration 3 adds a title and a pin to `runs`. Migration 4 adds `file_versions`. Migration 5 adds `resumeOf` and `agentSessionId` to `runs`. Migration 6 adds a run's measured size and the time of its clean-up. Migration 7 adds the event kind `advisor`. Migration 8 adds custom images and the image choice per project and agent. Migration 9 adds an index on the kind and time of events. Migration 10 adds memory links and memory proposals. Migration 11 adds `carriedInto` to `runs`. Migration 12 adds the event kind `browser`. Migration 13 adds the event kind `loss`. A database
/// whose `user_version` is newer than the code is refused and never written to.
public enum Migrations {
    /// Every migration of this build, in order. `Migration0001.sql` is the single source of the
    /// DDL.
    public static let all: [Migration] = [
        Migration(version: Migration0001.version, sql: Migration0001.sql),
        Migration(version: Migration0002.version, sql: Migration0002.sql),
        Migration(version: Migration0003.version, sql: Migration0003.sql),
        Migration(version: Migration0004.version, sql: Migration0004.sql),
        Migration(version: Migration0005.version, sql: Migration0005.sql),
        Migration(version: Migration0006.version, sql: Migration0006.sql),
        Migration(version: Migration0007.version, sql: Migration0007.sql),
        Migration(version: Migration0008.version, sql: Migration0008.sql),
        Migration(version: Migration0009.version, sql: Migration0009.sql),
        Migration(version: Migration0010.version, sql: Migration0010.sql),
        Migration(version: Migration0011.version, sql: Migration0011.sql),
        Migration(version: Migration0012.version, sql: Migration0012.sql),
        Migration(version: Migration0013.version, sql: Migration0013.sql),
        Migration(version: Migration0014.version, sql: Migration0014.sql),
        Migration(version: Migration0015.version, sql: Migration0015.sql),
        Migration(version: Migration0016.version, sql: Migration0016.sql),
        Migration(version: Migration0017.version, sql: Migration0017.sql),
        Migration(version: Migration0018.version, sql: Migration0018.sql),
        Migration(version: Migration0019.version, sql: Migration0019.sql),
        Migration(version: Migration0020.version, sql: Migration0020.sql),
        Migration(version: Migration0021.version, sql: Migration0021.sql),
        Migration(version: Migration0022.version, sql: Migration0022.sql),
        Migration(version: Migration0023.version, sql: Migration0023.sql),
        Migration(version: Migration0024.version, sql: Migration0024.sql),
        Migration(version: Migration0025.version, sql: Migration0025.sql),
        Migration(version: Migration0026.version, sql: Migration0026.sql),
        Migration(version: Migration0027.version, sql: Migration0027.sql),
    ]

    /// The file name of the copy made before a migration: `aviary.sqlite.v<n>.bak`, where `n`
    /// is the version being migrated from.
    public static func backupURL(for database: URL, fromVersion version: Int) -> URL {
        database.deletingLastPathComponent()
            .appendingPathComponent("\(database.lastPathComponent).v\(version).bak")
    }

    /// The result of `run`.
    public struct Outcome: Sendable, Equatable {
        public let fromVersion: Int
        public let toVersion: Int
        /// The verified copy taken before migrating, or nil when nothing was migrated or the
        /// database was empty.
        public let backup: URL?
    }

    /// Checks that `migrations` are numbered 1, 2, 3 ... without gaps.
    static func validate(_ migrations: [Migration]) throws {
        for (index, migration) in migrations.enumerated() where migration.version != index + 1 {
            throw AviaryError(
                .internal,
                message:
                    "The database migrations are numbered wrongly: migration \(index + 1) has version \(migration.version)."
            )
        }
    }

    /// Reads the schema version from the 100-byte header of the file, without SQLite.
    /// Returns nil when there is no file or it is empty (a new database). Throws when the file
    /// is not an SQLite database. Changes in a WAL file not yet checkpointed are not seen here;
    /// `run` checks again through SQLite before it writes anything.
    static func headerUserVersion(of url: URL) throws -> Int? {
        guard let handle = FileHandle(forReadingAtPath: url.path) else {
            if FileManager.default.fileExists(atPath: url.path) {
                throw AviaryError(
                    .internal, message: "The database at \(url.path) could not be read.")
            }
            return nil
        }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 100)) ?? Data()
        if header.isEmpty { return nil }
        let magic = Data("SQLite format 3\u{0}".utf8)
        guard header.count == 100, header.prefix(16) == magic else {
            throw AviaryError(
                .invalidState,
                message:
                    "The file at \(url.path) is not an Aviary database. Aviary does not open it; move it away to start with a new database."
            )
        }
        let bytes = [UInt8](header[60..<64])
        let value = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return Int(Int32(bitPattern: value))
    }

    /// The error for a database written by a newer Aviary.
    static func newerError(path: String, found: Int, known: Int) -> AviaryError {
        AviaryError(
            .invalidState,
            message:
                "The database at \(path) has schema version \(found), but this version of Aviary knows only up to version \(known). It was made by a newer Aviary. Aviary does not open it; install that newer version again."
        )
    }

    /// Brings the database open in `pool` up to the last of `migrations`. Runs inside a
    /// barrier, so nothing else reads or writes meanwhile.
    ///
    /// Before migrating a database that already has a version, the WAL is checkpointed and the
    /// file is copied aside as `aviary.sqlite.v<n>.bak`; the copy is opened and its row counts
    /// compared with the original before any migration runs. Each migration runs in its own
    /// transaction together with its `user_version`, so a failed step leaves the previous
    /// version in place.
    static func run(
        pool: DatabasePool, databaseURL: URL, migrations: [Migration]
    ) throws -> Outcome {
        try validate(migrations)
        let latest = migrations.last?.version ?? 0
        return try pool.barrierWriteWithoutTransaction { db in
            let current = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            if current > latest {
                throw newerError(path: databaseURL.path, found: current, known: latest)
            }
            if current == 0 {
                let objects =
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'"
                    ) ?? 0
                if objects > 0 {
                    // A file with tables but schema version 0 was not made by
                    // Aviary (Aviary sets the version in the same transaction as the tables).
                    // There is no migration from older schemas, so it is refused.
                    throw AviaryError(
                        .invalidState,
                        message:
                            "The database at \(databaseURL.path) has tables but no schema version. It was not made by this version of Aviary, and Aviary does not open it."
                    )
                }
            }
            if current == latest {
                return Outcome(fromVersion: current, toVersion: current, backup: nil)
            }

            var backup: URL?
            if current > 0 {
                backup = try backUp(db, databaseURL: databaseURL, version: current)
            }
            for migration in migrations where migration.version > current {
                try db.inTransaction {
                    try db.execute(sql: migration.sql)
                    try db.execute(sql: "PRAGMA user_version = \(migration.version)")
                    return .commit
                }
            }
            return Outcome(fromVersion: current, toVersion: latest, backup: backup)
        }
    }

    /// Checkpoints the WAL into the main file, copies the file aside and verifies the copy.
    private static func backUp(
        _ db: GRDB.Database, databaseURL: URL, version: Int
    ) throws -> URL {
        let target = backupURL(for: databaseURL, fromVersion: version)
        let result = try db.checkpoint(.truncate)
        guard result.walFrameCount == result.checkpointedFrameCount else {
            throw AviaryError(
                .internal,
                message:
                    "The database could not be checkpointed before its migration, so no copy was made and nothing was migrated."
            )
        }
        let manager = FileManager.default
        // An older copy for the same version is replaced. It can only come from
        // an earlier attempt that failed, and each migration step rolls back on failure, so the
        // file being copied is at that same version.
        if manager.fileExists(atPath: target.path) {
            try manager.removeItem(at: target)
        }
        do {
            try manager.copyItem(at: databaseURL, to: target)
        } catch {
            throw AviaryError(
                .internal,
                message:
                    "The database could not be copied to \(target.path) before its migration: \(error.localizedDescription). Nothing was migrated."
            )
        }
        try verify(copy: target, against: db)
        return target
    }

    /// Opens the copy and compares its tables and their row counts with the open database.
    private static func verify(copy: URL, against db: GRDB.Database) throws {
        let original = try rowCounts(db)
        let copied: [String: Int]
        do {
            // A plain queue: GRDB leaves the journal mode alone, and only reads are made.
            let queue = try DatabaseQueue(path: copy.path)
            copied = try queue.read { try rowCounts($0) }
            try queue.close()
        } catch {
            throw AviaryError(
                .internal,
                message:
                    "The copy \(copy.path) made before the migration could not be read: \(error). Nothing was migrated."
            )
        }
        removeEmptySideFiles(of: copy)
        guard copied == original else {
            throw AviaryError(
                .internal,
                message:
                    "The copy \(copy.path) made before the migration does not match the database. Nothing was migrated."
            )
        }
    }

    /// Every table of the schema with its row count.
    static func rowCounts(_ db: GRDB.Database) throws -> [String: Int] {
        let names = try String.fetchAll(
            db,
            sql:
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
        )
        var counts: [String: Int] = [:]
        for name in names {
            let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            counts[name] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(quoted)") ?? 0
        }
        return counts
    }

    /// Opening the copy for the check can leave an empty `-wal` and a `-shm` beside it.
    private static func removeEmptySideFiles(of copy: URL) {
        let wal = copy.path + "-wal"
        var info = stat()
        if lstat(wal, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_size == 0 {
            unlink(wal)
            unlink(copy.path + "-shm")
        } else if lstat(wal, &info) != 0 {
            unlink(copy.path + "-shm")
        }
    }
}
