import AviaryKit
import Foundation
import GRDB

/// The database: `<data folder>/aviary.sqlite`, opened through a GRDB
/// `DatabasePool` in WAL mode and migrated on open.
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
    /// Seals the ended runs a write touched, before the write ends (`LateSeals.swift`).
    public nonisolated let lateSealer = LateSealer()

    /// The path of the database file inside `folder`. Pure path work.
    public static func url(in folder: DataFolder) -> URL {
        folder.root.appendingPathComponent(fileName, isDirectory: false)
    }

    /// The settings the database is opened with.
    ///
    /// Only WAL mode is required; `DatabasePool` always opens in WAL mode.
    /// Foreign keys. The schema declares none, so GRDB's default (enforcement on)
    /// has no effect and is kept. Busy handling and the other pragmas keep GRDB's defaults,
    /// since only aviaryd writes the database and GRDB serialises its writes.
    ///
    /// Durable commit: every connection sets `synchronous=FULL`, `fullfsync=ON` and
    /// `checkpoint_fullfsync=ON`, so a committed event survives power loss. GRDB's own default
    /// is `synchronous=NORMAL`. `pragmaOverrides` is a test seam: it runs after the standard
    /// settings so a test can force a different value and see the open fail.
    static func configuration(pragmaOverrides: [String: String] = [:]) -> Configuration {
        var configuration = Configuration()
        configuration.label = "aviary.database"
        configuration.foreignKeysEnabled = true
        configuration.journalMode = .wal
        configuration.prepareDatabase { db in
            try applyDurability(db, pragmaOverrides: pragmaOverrides)
        }
        return configuration
    }

    /// GRDB sets `synchronous=NORMAL` on the pool's writer after `prepareDatabase`, so the
    /// writer is set again in `init` through this function, outside any transaction.
    static func applyDurability(_ db: GRDB.Database, pragmaOverrides: [String: String]) throws {
        try db.execute(sql: "PRAGMA synchronous = FULL")
        try db.execute(sql: "PRAGMA fullfsync = ON")
        try db.execute(sql: "PRAGMA checkpoint_fullfsync = ON")
        for (name, value) in pragmaOverrides.sorted(by: { $0.key < $1.key }) {
            try db.execute(sql: "PRAGMA \(name) = \(value)")
        }
    }

    /// The durability settings, as `PRAGMA` returns them: synchronous 2 is FULL.
    static let requiredPragmas: [(name: String, value: Int)] = [
        ("synchronous", 2), ("fullfsync", 1), ("checkpoint_fullfsync", 1),
    ]

    /// Reads the three settings back on the writer connection and throws when one differs.
    static func verifyDurability(_ pool: DatabasePool, pragmaOverrides: [String: String]) throws {
        let found: [(String, Int?)] = try pool.writeWithoutTransaction { db in
            try applyDurability(db, pragmaOverrides: pragmaOverrides)
            return try requiredPragmas.map {
                ($0.name, try Int.fetchOne(db, sql: "PRAGMA \($0.name)"))
            }
        }
        for (index, entry) in requiredPragmas.enumerated() where found[index].1 != entry.value {
            throw AviaryError(
                .internal,
                message:
                    "The database is not durable: PRAGMA \(entry.name) is "
                    + "\(found[index].1.map(String.init) ?? "unknown"), not \(entry.value).")
        }
    }

    /// Opens (creating when absent) and migrates the database in `folder`.
    ///
    /// A database with a newer schema version than `migrations` is refused: when the file
    /// header already shows it, SQLite never opens the file; otherwise the check made through
    /// SQLite stops before anything is written.
    public init(folder: DataFolder, migrations: [Migration] = Migrations.all) throws {
        try self.init(folder: folder, migrations: migrations, pragmaOverrides: [:])
    }

    init(
        folder: DataFolder, migrations: [Migration] = Migrations.all,
        pragmaOverrides: [String: String]
    ) throws {
        try Migrations.validate(migrations)
        let url = Self.url(in: folder)
        let latest = migrations.last?.version ?? 0
        if let found = try Migrations.headerUserVersion(of: url), found > latest {
            throw Migrations.newerError(path: url.path, found: found, known: latest)
        }
        let pool: DatabasePool
        do {
            pool = try DatabasePool(
                path: url.path, configuration: Self.configuration(pragmaOverrides: pragmaOverrides))
            try Self.verifyDurability(pool, pragmaOverrides: pragmaOverrides)
        } catch let error as AviaryError {
            throw error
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

    /// Runs `body` in a write transaction. An ended run it wrote an event to is sealed in the same
    /// transaction (`LateSeals.swift`).
    public func write<T: Sendable>(
        _ body: @Sendable (GRDB.Database) throws -> T
    ) async throws -> T {
        try await writeSealing(body)
    }

    /// Closes every connection. The actor is unusable afterwards.
    public func close() throws {
        try pool.close()
    }
}
