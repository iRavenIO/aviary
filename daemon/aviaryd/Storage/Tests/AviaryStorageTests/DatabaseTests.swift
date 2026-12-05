import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Every test works in a fresh temporary home folder; nothing reaches the real data folder.
@Suite struct DatabaseTests {
    private struct Fixture {
        let home: URL
        let folder: DataFolder
        var databaseURL: URL { AviaryDatabase.url(in: folder) }

        init() throws {
            home = try makeTemporaryHome()
            folder = try DataFolder.open(home: home)
        }

        func remove() { try? FileManager.default.removeItem(at: home) }
    }

    /// A stand-in next migration, to exercise the path from the current version to the next.
    private static let migration2 = Migration(
        version: SchemaVersion.current + 1,
        sql: "CREATE TABLE simulated_next (id INTEGER NOT NULL PRIMARY KEY);")
    private static let now = SchemaVersion.current
    private static let next = SchemaVersion.current + 1

    private static let runID = RunID(rawValue: "run_01JD0000000000000000000000")!
    private static let otherRunID = RunID(rawValue: "run_01JD0000000000000000000001")!

    private func tableNames(_ db: GRDB.Database) throws -> [String] {
        try String.fetchAll(
            db,
            sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
    }

    /// The values of the first row of `sql`, as stored (Row itself is not Sendable).
    private func values(
        _ db: GRDB.Database, sql: String, arguments: StatementArguments = []
    ) throws -> [DatabaseValue] {
        guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else { return [] }
        return Array(row.databaseValues)
    }

    private func sampleProject(_ id: String = "p_abc123") -> Project {
        Project(
            id: id, path: "/Users/someone/code/\(id)", name: "Code \(id)", volumeId: "vol-1",
            fileId: "file-9", configHash: "c0ffee", configValid: true,
            createdAt: 1_731_580_000_123_456, lastRunAt: 1_731_580_100_000_001)
    }

    // MARK: Opening and migrating

    @Test func migratesFromEmptyToVersionOne() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(!FileManager.default.fileExists(atPath: fixture.databaseURL.path))

        let database = try AviaryDatabase(folder: fixture.folder)
        #expect(database.url == fixture.folder.root.appendingPathComponent("aviary.sqlite"))
        #expect(
            database.migration
                == .init(fromVersion: 0, toVersion: SchemaVersion.current, backup: nil))
        #expect(try await database.schemaVersion() == SchemaVersion.current)
        #expect(Migrations.all.last?.version == SchemaVersion.current)

        let (journal, tables, grdbTables) = try await database.read { db in
            (
                try String.fetchOne(db, sql: "PRAGMA journal_mode"),
                try self.tableNames(db),
                try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE 'grdb_%'")
            )
        }
        #expect(journal == "wal")
        for table in ["projects", "runs", "events", "events_fts", "images", "blob_refs"] {
            #expect(tables.contains(table), "table \(table)")
        }
        #expect(grdbTables == 0, "the version is kept in user_version, not a GRDB table")
        let backups = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.root.path)
            .filter { $0.hasSuffix(".bak") }
        #expect(backups.isEmpty, "an empty database is not copied aside")
        try await database.close()
    }

    @Test func reopenIsANoOp() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try AviaryDatabase(folder: fixture.folder)
        try await first.write { db in try self.sampleProject().insert(db) }
        let schemaBefore = try await first.read { db in
            try String?.fetchAll(db, sql: "SELECT sql FROM sqlite_master ORDER BY name")
        }
        try await first.close()

        let second = try AviaryDatabase(folder: fixture.folder)
        #expect(
            second.migration
                == .init(
                    fromVersion: SchemaVersion.current, toVersion: SchemaVersion.current,
                    backup: nil))
        #expect(try await second.schemaVersion() == SchemaVersion.current)
        let (schemaAfter, project) = try await second.read { db in
            (
                try String?.fetchAll(db, sql: "SELECT sql FROM sqlite_master ORDER BY name"),
                try Project.fetchOne(db, key: "p_abc123")
            )
        }
        #expect(schemaAfter == schemaBefore)
        #expect(project == sampleProject())
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.root.path)
        #expect(!names.contains { $0.hasSuffix(".bak") })
        try await second.close()
    }

    @Test func backupIsMadeAndVerifiedBeforeASimulatedVersionTwoMigration() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try AviaryDatabase(folder: fixture.folder)
        try await first.write { db in
            try self.sampleProject("p_one").insert(db)
            try self.sampleProject("p_two").insert(db)
            try db.insertEvent(
                Event(
                    runId: Self.runID, id: 1, ts: 1, kind: .lifecycle, source: .hostVM,
                    trust: .host, summary: "Started", status: .ok),
                searchContent: "boot")
        }
        // Counted after the commit: FTS5 writes its index tables when the transaction ends.
        let countsBefore = try await first.read { try Migrations.rowCounts($0) }
        try await first.close()

        let second = try AviaryDatabase(
            folder: fixture.folder, migrations: Migrations.all + [Self.migration2])
        let backup = fixture.folder.root.appendingPathComponent("aviary.sqlite.v\(Self.now).bak")
        #expect(
            second.migration == .init(fromVersion: Self.now, toVersion: Self.next, backup: backup))
        #expect(try await second.schemaVersion() == Self.next)
        #expect(try await second.read { try self.tableNames($0) }.contains("simulated_next"))
        try await second.close()

        // Open the copy on its own: it is the current version with every row the original had.
        #expect(FileManager.default.fileExists(atPath: backup.path))
        let leftovers = try FileManager.default.contentsOfDirectory(
            atPath: fixture.folder.root.path
        ).filter { $0.hasPrefix("aviary.sqlite.v\(Self.now).bak-") }
        #expect(leftovers.isEmpty, "checking the copy leaves no -wal or -shm beside it")
        let copy = try DatabaseQueue(path: backup.path)
        let (copyVersion, copyCounts) = try await copy.read { db in
            (try Int.fetchOne(db, sql: "PRAGMA user_version"), try Migrations.rowCounts(db))
        }
        try copy.close()
        #expect(copyVersion == Self.now)
        #expect(copyCounts == countsBefore)
        #expect(copyCounts["projects"] == 2)
        #expect(copyCounts["events"] == 1)
    }

    @Test func failedMigrationLeavesThePreviousVersion() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await AviaryDatabase(folder: fixture.folder).close()
        let broken = Migration(
            version: Self.next, sql: "CREATE TABLE half_done (id INTEGER); THIS IS NOT SQL;")
        #expect(throws: AviaryError.self) {
            _ = try AviaryDatabase(folder: fixture.folder, migrations: Migrations.all + [broken])
        }
        let reopened = try AviaryDatabase(folder: fixture.folder)
        #expect(try await reopened.schemaVersion() == Self.now)
        #expect(try await !reopened.read { try self.tableNames($0) }.contains("half_done"))
        try await reopened.close()
    }

    @Test func newerDatabaseIsRefusedAndLeftUntouched() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await AviaryDatabase(
            folder: fixture.folder, migrations: Migrations.all + [Self.migration2]
        ).close()
        let before = try Data(contentsOf: fixture.databaseURL)

        let error = #expect(throws: AviaryError.self) {
            _ = try AviaryDatabase(folder: fixture.folder)
        }
        #expect(error?.code == .invalidState)
        #expect(error?.message.contains("schema version \(Self.next)") == true)
        #expect(error?.message.contains("up to version \(Self.now)") == true)
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.root.path)
        #expect(!names.contains { $0.hasSuffix(".bak") })
    }

    @Test func newerVersionOnlyInTheWALIsRefusedBeforeAnyWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // Version 1 in the file header, version 2 written but left in the WAL.
        try await AviaryDatabase(folder: fixture.folder).close()
        var config = Configuration()
        config.journalMode = .wal
        let pool = try DatabasePool(path: fixture.databaseURL.path, configuration: config)
        try await pool.write { db in try db.execute(sql: "PRAGMA user_version = \(Self.next)") }
        #expect(try Migrations.headerUserVersion(of: fixture.databaseURL) == SchemaVersion.current)

        let error = #expect(throws: AviaryError.self) {
            _ = try AviaryDatabase(folder: fixture.folder)
        }
        #expect(error?.message.contains("schema version \(Self.next)") == true)
        try pool.close()
    }

    @Test func foreignFilesAreRefused() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Data("not a database at all, just text".utf8).write(to: fixture.databaseURL)
        #expect(throws: AviaryError.self) { _ = try AviaryDatabase(folder: fixture.folder) }

        try FileManager.default.removeItem(at: fixture.databaseURL)
        let queue = try DatabaseQueue(path: fixture.databaseURL.path)
        try await queue.write { db in try db.execute(sql: "CREATE TABLE stranger (x)") }
        try queue.close()
        let error = #expect(throws: AviaryError.self) {
            _ = try AviaryDatabase(folder: fixture.folder)
        }
        #expect(error?.message.contains("no schema version") == true)
    }

    @Test func misnumberedMigrationsAreRejected() {
        #expect(throws: AviaryError.self) { try Migrations.validate([Self.migration2]) }
        #expect(throws: Never.self) { try Migrations.validate(Migrations.all) }
    }

    // MARK: Search

    @Test func fullTextSearchFindsAnInsertedEvent() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        try await database.write { db in
            try db.insertEvent(
                Event(
                    runId: Self.runID, id: 1, ts: 10, kind: .tool, source: .agentHook,
                    trust: .agent, summary: "Ran npm install", status: .ok),
                searchContent: "added 312 packages from the registry")
            try db.insertEvent(
                Event(
                    runId: Self.runID, id: 2, ts: 20, kind: .net, source: .hostGateway,
                    trust: .host, summary: "GET registry.npmjs.org", status: .blocked))
            try db.insertEvent(
                Event(
                    runId: Self.otherRunID, id: 1, ts: 30, kind: .assistant,
                    source: .agentOTel, trust: .agent, summary: "Thinking about packages",
                    status: .ok))
        }
        let (bySummary, byContent, inOneRun, none) = try await database.read { db in
            (
                try db.searchEvents("npm install"),
                try db.searchEvents("packages"),
                try db.searchEvents("packages", runId: Self.runID),
                try db.searchEvents("\"quoted\" OR nothing")
            )
        }
        #expect(bySummary.map(\.id) == [1])
        #expect(bySummary.first?.summary == "Ran npm install")
        #expect(
            byContent.map { "\($0.runId)/\($0.id)" }.sorted() == [
                "\(Self.runID)/1", "\(Self.otherRunID)/1",
            ])
        #expect(inOneRun.map(\.id) == [1])
        #expect(none.isEmpty)
        try await database.close()
    }

    // MARK: Blob references

    @Test func blobIsDeletedOnlyWhenItsLastReferenceGoes() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        let store = BlobStore(folder: fixture.folder)
        let refs = BlobRefs(database: database, store: store)

        let hash = try await refs.store(Data("request body".utf8), for: Self.runID)
        try await refs.add(hash, for: Self.otherRunID)
        try await refs.add(hash, for: Self.otherRunID)  // a second add is the same row
        #expect(try await refs.referenceCount(hash) == 2)

        #expect(try await refs.remove(hash, for: Self.runID) == false)
        #expect(try store.contains(hash: hash))
        #expect(try await refs.referenceCount(hash) == 1)

        #expect(try await refs.remove(hash, for: Self.otherRunID) == true)
        #expect(try !store.contains(hash: hash))
        #expect(try await refs.referenceCount(hash) == 0)

        await #expect(throws: AviaryError.self) {
            try await refs.add(hash, for: Self.runID)
        }
        try await database.close()
    }

    @Test func removingARunDeletesOnlyItsUnsharedBlobs() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        let store = BlobStore(folder: fixture.folder)
        let refs = BlobRefs(database: database, store: store)

        let own = try await refs.store(Data("only this run".utf8), for: Self.runID)
        let shared = try await refs.store(Data("both runs".utf8), for: Self.runID)
        try await refs.add(shared, for: Self.otherRunID)

        #expect(try await refs.removeAll(for: Self.runID) == [own])
        #expect(try !store.contains(hash: own))
        #expect(try store.contains(hash: shared))
        try await database.close()
    }

    @Test func buildLogBlobCountsAsReferenced() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        let store = BlobStore(folder: fixture.folder)
        let refs = BlobRefs(database: database, store: store)

        let log = try await refs.store(Data("step 1 ok\nstep 2 ok\n".utf8), for: Self.runID)
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO image_builds (id, kind, trigger, state, logBlob)
                    VALUES ('build-1', 'base', 'manual', 'succeeded', ?)
                    """,
                arguments: [log])
        }
        #expect(try await refs.remove(log, for: Self.runID) == false)
        #expect(try store.contains(hash: log))
        #expect(try await refs.deleteIfUnreferenced(log) == false)

        try await database.write { db in
            try db.execute(sql: "DELETE FROM image_builds WHERE id = 'build-1'")
        }
        #expect(try await refs.deleteIfUnreferenced(log) == true)
        #expect(try !store.contains(hash: log))
        try await database.close()
    }

    // MARK: Round trips

    @Test func projectRoundTrip() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        let full = sampleProject()
        let sparse = Project(
            id: "p_sparse", path: "/tmp/sparse", name: "Sparse", configValid: false,
            createdAt: 1)
        let (readFull, readSparse, types) = try await database.write { db in
            try full.insert(db)
            try sparse.insert(db)
            return (
                try Project.fetchOne(db, key: full.id),
                try Project.fetchOne(db, key: sparse.id),
                try self.values(
                    db,
                    sql:
                        "SELECT typeof(createdAt), typeof(lastRunAt), typeof(configValid) FROM projects WHERE id = ?",
                    arguments: [full.id])
            )
        }
        #expect(readFull == full)
        #expect(readSparse == sparse)
        #expect(types[0] == "integer".databaseValue)
        #expect(types[1] == "integer".databaseValue)
        #expect(types[2] == "integer".databaseValue)
        try await database.close()
    }

    @Test func imageRoundTrip() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        let image = Image(
            id: "img_01JD0000000000000000000002", kind: .project, baseDefinition: "ubuntu-24.04",
            projectId: "p_abc123", agentId: "claude", guest: .linux, version: 3,
            imageKey: "key-abc", digest: "sha256:aa",
            baseImageId: "base_01JD0000000000000000000003",
            configSchema: 1, configHash: "c0ffee", state: .superseded, current: false,
            path: "images/project/img_01JD0000000000000000000002", sizeBytes: 21_474_836_480,
            builtAt: 1_731_580_000_000_007, buildId: "build-7",
            manifest: .object([
                "layers": .array([.string("a"), .int(2), .double(2.5), .bool(true), .null]),
                "name": .string("img/project"),
            ]))
        let (read, types) = try await database.write { db in
            try image.insert(db)
            return (
                try Image.fetchOne(db, key: image.id),
                try self.values(
                    db,
                    sql:
                        "SELECT typeof(builtAt), typeof(sizeBytes), typeof(current), typeof(manifest) FROM images"
                )
            )
        }
        #expect(read == image)
        #expect(types[0] == "integer".databaseValue)
        #expect(types[1] == "integer".databaseValue)
        #expect(types[2] == "integer".databaseValue)
        #expect(types[3] == "text".databaseValue)
        try await database.close()
    }

    @Test func runRoundTripWithABaseImage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        let baseID = BaseImageID(rawValue: "base_01JD0000000000000000000004")!
        let run = Run(
            id: Self.runID, projectId: "p_abc123", agentId: "claude", agentVersion: "2.1.0",
            vmId: "vm-018", state: .completed, exitCode: 3, startedAt: 1_731_580_000_000_001,
            endedAt: 1_731_580_999_999_999, cwd: "/workspace/sub", argv: ["claude", "-p", "a b"],
            imageId: .base(baseID), imageVersion: 1, imageDigest: "sha256:bb",
            profile: "strict", filesystemMode: .isolated, guestUser: .agent, guestUid: 501,
            guestPrivileged: true, networkMode: .allowlist, changeApply: .manual,
            changeStatus: .partial, snapshotTaken: true,
            effectiveConfig: .object(["run": .object(["network": .string("allowlist")])]),
            configOrigins: .object(["run.network.mode": .string("DEFAULT")]),
            configHash: "hash-1", coverage: .array([.string("net"), .string("file")]),
            gapCount: 2, chainHead: "ab12", stats: .object(["files": .int(12)]))
        let minimal = Run(
            id: Self.otherRunID, projectId: "p_abc123", agentId: "claude", state: .queued,
            cwd: "/workspace", profile: "open-network", filesystemMode: .direct,
            guestUser: "builder", networkMode: .open)
        let (readRun, readMinimal, row) = try await database.write { db in
            try run.insert(db)
            try minimal.insert(db)
            return (
                try Run.fetchOne(db, key: run.id.rawValue),
                try Run.fetchOne(db, key: minimal.id.rawValue),
                try self.values(
                    db,
                    sql:
                        "SELECT typeof(startedAt), typeof(endedAt), startedAt, endedAt, imageId, argv FROM runs WHERE id = ?",
                    arguments: [run.id.rawValue])
            )
        }
        #expect(readRun == run)
        #expect(readRun?.imageId == .base(baseID))
        #expect(readMinimal == minimal)
        #expect(row[0] == "integer".databaseValue)
        #expect(row[1] == "integer".databaseValue)
        #expect(row[2] == Int64(1_731_580_000_000_001).databaseValue)
        #expect(row[3] == Int64(1_731_580_999_999_999).databaseValue)
        #expect(row[4] == "base_01JD0000000000000000000004".databaseValue)
        #expect(row[5] == #"["claude","-p","a b"]"#.databaseValue)
        try await database.close()
    }

    @Test func eventRoundTripAtTheSummaryLimit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let database = try AviaryDatabase(folder: fixture.folder)
        // 100 thumbs up with a skin tone: 200 Unicode scalars, 100 characters.
        let summary = String(repeating: "\u{1F44D}\u{1F3FD}", count: 100)
        #expect(summary.unicodeScalars.count == Event.maxSummaryScalars)
        let event = Event(
            runId: Self.runID, id: 42, ts: 1_731_580_000_000_123, endTs: 1_731_580_000_999_999,
            kind: .tool, source: .agentHook, trust: .agent, parentId: 41, toolUseId: "tu_1",
            summary: summary, status: .error,
            attrs: .object(["exit": .int(1), "path": .string("/a/b")]),
            blobs: .array([.string(String(repeating: "a", count: 64))]),
            prevHash: "00ff", hash: "ff00")
        let (read, row) = try await database.write { db in
            try event.insert(db)
            return (
                try Event.fetchOne(db, key: ["runId": event.runId.rawValue, "id": event.id]),
                try self.values(
                    db,
                    sql:
                        "SELECT typeof(ts), typeof(endTs), ts, endTs, length(summary) FROM events"
                )
            )
        }
        #expect(read == event)
        #expect(row[0] == "integer".databaseValue)
        #expect(row[1] == "integer".databaseValue)
        #expect(row[2] == Int64(1_731_580_000_000_123).databaseValue)
        #expect(row[3] == Int64(1_731_580_000_999_999).databaseValue)
        #expect(row[4] == 200.databaseValue)

        var longer = event
        longer.id = 43
        longer.summary = summary + "x"
        let tooLong = longer
        await #expect(throws: DatabaseError.self) {
            try await database.write { db in try tooLong.insert(db) }
        }
        try await database.close()
    }
}
