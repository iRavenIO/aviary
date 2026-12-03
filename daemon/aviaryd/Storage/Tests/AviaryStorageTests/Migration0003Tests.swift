import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 3 (ruling E69): a title and a pin on `runs`.
@Suite struct Migration0003Tests {
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-m3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func run() -> Run {
        Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p-abc123", agentId: "claude-code",
            state: .completed, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
    }

    @Test func migrationFromTwoKeepsRowsAndAddsTheColumns() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let upToTwo = [
            Migration(version: Migration0001.version, sql: Migration0001.sql),
            Migration(version: Migration0002.version, sql: Migration0002.sql),
        ]
        let first = try AviaryDatabase(folder: folder, migrations: upToTwo)
        let stored = run()
        try await first.write { db in
            try db.insertProject(
                Project(id: "p-abc123", path: "/work/p", name: "p", configValid: true, createdAt: 5)
            )
            // The row is written in the shape of schema 2, which has no title and no pin.
            try db.execute(
                sql: """
                    INSERT INTO runs (id, projectId, agentId, state, cwd, profile, filesystemMode,
                        guestUser, guestPrivileged, networkMode, changeStatus, snapshotTaken,
                        gapCount, argv, guestUid)
                    VALUES (?, 'p-abc123', 'claude-code', 'completed', '/work/p', 'default',
                        'isolated', 'agent', 0, 'allowlist', 'none', 0, 0, '[]', 1000)
                    """, arguments: [stored.id.rawValue])
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.fromVersion == 2)
        #expect(second.migration.toVersion == SchemaVersion.current)
        let read = try await second.read { db in try db.run(id: stored.id) }
        #expect(read?.title == nil)
        #expect(read?.pinned == false)
        #expect(read?.cwd == "/work/p")
        try await second.close()
    }

    @Test func labelIsSetClearedAndPinned() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let stored = run()
        try await database.write { db in
            try db.insertProject(
                Project(id: "p-abc123", path: "/work/p", name: "p", configValid: true, createdAt: 5)
            )
            try db.insertRun(stored)
        }
        let id = stored.id
        try await database.write {
            try $0.setRunLabel(id: id, title: .some("Fix login"), pinned: true)
        }
        var read = try await database.read { try $0.run(id: id) }
        #expect(read?.title == "Fix login" && read?.pinned == true)

        // A nil title leaves the title; a nil pin leaves the pin.
        try await database.write { try $0.setRunLabel(id: id, title: nil, pinned: false) }
        read = try await database.read { try $0.run(id: id) }
        #expect(read?.title == "Fix login" && read?.pinned == false)
        try await database.write { try $0.setRunLabel(id: id, title: .some(nil), pinned: nil) }
        read = try await database.read { try $0.run(id: id) }
        #expect(read?.title == nil && read?.pinned == false)

        let missing = RunID(generator: ULIDGenerator())
        await #expect(throws: (any Error).self) {
            try await database.write {
                try $0.setRunLabel(id: missing, title: .some("x"), pinned: nil)
            }
        }
        try await database.close()
    }
}
