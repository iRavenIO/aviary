import AviaryKit
import Foundation
import GRDB

/// The database of spec 13.10: `<data folder>/aviary.sqlite`, opened through a GRDB
/// `DatabasePool` in WAL mode (spec 13.9) and migrated on open.
///
/// The data folder is always passed in, so a caller with a temporary folder can never reach
/// the real one.
public actor AviaryDatabase {
    public static let fileName = "aviary.sqlite"

    /// The database file.
    public nonisolated let url: URL
    /// What opening did to the schema.
    public nonisolated let migration: Migrations.Outcome
    nonisolated let pool: DatabasePool

    /// The path of the database file inside `folder`. Pure path work.
    public static func url(in folder: DataFolder) -> URL {
        folder.root.appendingPathComponent(fileName, isDirectory: false)
    }

    /// The settings the database is opened with.
    ///
    /// Spec 13.9 names WAL mode and nothing else; `DatabasePool` always opens in WAL mode.
    /// Spec is silent: foreign keys. 13.10 declares none, so GRDB's default (enforcement on)
    /// has no effect and is kept. Busy handling and the other pragmas keep GRDB's defaults,
    /// since only aviaryd writes the database (13.9) and GRDB serialises its writes.
    static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.label = "aviary.database"
        configuration.foreignKeysEnabled = true
        configuration.journalMode = .wal
        return configuration
    }

    /// Opens (creating when absent) and migrates the database in `folder`.
    ///
    /// A database with a newer schema version than `migrations` is refused: when the file
    /// header already shows it, SQLite never opens the file; otherwise the check made through
    /// SQLite stops before anything is written.
    public init(folder: DataFolder, migrations: [Migration] = Migrations.all) throws {
        try Migrations.validate(migrations)
        let url = Self.url(in: folder)
        let latest = migrations.last?.version ?? 0
        if let found = try Migrations.headerUserVersion(of: url), found > latest {
            throw Migrations.newerError(path: url.path, found: found, known: latest)
        }
        let pool: DatabasePool
        do {
            pool = try DatabasePool(path: url.path, configuration: Self.configuration())
        } catch {
            throw AviaryError(
                .internal, message: "The database at \(url.path) could not be opened: \(error)")
        }
        do {
            self.migration = try Migrations.run(
                pool: pool, databaseURL: url, migrations: migrations)
        } catch let error as AviaryError {
            try? pool.close()
            throw error
        } catch {
            try? pool.close()
            throw AviaryError(
                .internal,
                message: "The database at \(url.path) could not be migrated: \(error)")
        }
        self.url = url
        self.pool = pool
    }

    /// The schema version recorded in the file.
    public func schemaVersion() async throws -> Int {
        try await pool.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? 0 }
    }

    /// Runs `body` in a read transaction.
    public func read<T: Sendable>(
        _ body: @Sendable (GRDB.Database) throws -> T
    ) async throws -> T {
        try await pool.read(body)
    }

    /// Runs `body` in a write transaction.
    public func write<T: Sendable>(
        _ body: @Sendable (GRDB.Database) throws -> T
    ) async throws -> T {
        try await pool.write(body)
    }

    /// Closes every connection. The actor is unusable afterwards.
    public func close() throws {
        try pool.close()
    }
}
