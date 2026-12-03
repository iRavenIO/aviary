import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 6 (ruling E93): a run's measured size and the time of its clean-up.
@Suite struct Migration0006Tests {
    private func run() -> Run {
        Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p-abc123", agentId: "claude-code",
            state: .completed, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
    }

    private func project() -> Project {
        Project(id: "p-abc123", path: "/work/p", name: "p", configValid: true, createdAt: 5)
    }

    @Test func schemaVersionIsSix() {
        #expect(SchemaVersion.current == 6)
        #expect(Migration0006.version == SchemaVersion.current)
        #expect(Migrations.all.last?.version == 6)
    }

    @Test func migrationFromFiveKeepsRowsAndAddsTheColumns() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let upToFive = Array(Migrations.all.prefix(5))
        #expect(upToFive.last?.version == 5)
        let first = try AviaryDatabase(folder: folder, migrations: upToFive)
        let stored = run()
        try await first.write { db in
            try db.insertProject(project())
            // The row is written in the shape of schema 5, which has no size columns.
            try db.execute(
                sql: """
                    INSERT INTO runs (id, projectId, agentId, state, cwd, profile, filesystemMode,
                        guestUser, guestPrivileged, networkMode, changeStatus, snapshotTaken,
                        gapCount, argv, guestUid, title, pinned, resumeOf)
                    VALUES (?, 'p-abc123', 'claude-code', 'completed', '/work/p', 'default',
                        'isolated', 'agent', 0, 'allowlist', 'none', 0, 0, '[]', 1000, 'Kept', 1,
                        NULL)
                    """, arguments: [stored.id.rawValue])
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.fromVersion == 5)
        #expect(second.migration.toVersion == 6)
        let read = try await second.read { db in try db.run(id: stored.id) }
        #expect(read?.title == "Kept")
        #expect(read?.pinned == true)
        #expect(read?.diskBytes == nil)
        #expect(read?.diskApparentBytes == nil)
        #expect(read?.diskMeasuredAt == nil)
        #expect(read?.cleanedAt == nil)
        try await second.close()
    }

    @Test func diskUseIsStoredAndAMissingRunIsNotFound() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let stored = run()
        try await database.write { db in
            try db.insertProject(project())
            try db.insertRun(stored)
        }
        let id = stored.id
        try await database.write {
            try $0.setRunDiskUse(
                id: id, use: RunDiskUse(bytes: 12, apparentBytes: 4400), measuredAt: 77)
        }
        let read = try await database.read { try $0.run(id: id) }
        #expect(read?.diskBytes == 12)
        #expect(read?.diskApparentBytes == 4400)
        #expect(read?.diskMeasuredAt == 77)
        #expect(read?.cleanedAt == nil)
        #expect(read?.title == nil)

        // Every column round-trips through the record.
        var full = stored
        full.id = RunID(generator: ULIDGenerator())
        full.diskBytes = 1
        full.diskApparentBytes = 2
        full.diskMeasuredAt = 3
        full.cleanedAt = 4
        try await database.write { [full] in try $0.insertRun(full) }
        let fullId = full.id
        #expect(try await database.read { try $0.run(id: fullId) } == full)

        let missing = RunID(generator: ULIDGenerator())
        do {
            try await database.write {
                try $0.setRunDiskUse(
                    id: missing, use: RunDiskUse(bytes: 1, apparentBytes: 1), measuredAt: 1)
            }
            Issue.record("a missing run must be refused")
        } catch let error as AviaryError {
            #expect(error.code == .notFound)
        }
        try await database.close()
    }
}
