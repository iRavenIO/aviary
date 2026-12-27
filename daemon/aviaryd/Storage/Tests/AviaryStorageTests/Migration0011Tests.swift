import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// Migration 11 on a version 10 database with rows keeps them, with no carry.
@Suite struct Migration0011Tests {
    @Test func fromTenEveryRowIsKeptAndNothingIsCarried() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(10)))
        let id = RunID(generator: ULIDGenerator())
        try await first.write { db in
            try db.insertProject(
                Project(id: "p-a", path: "/work/a", name: "a", configValid: true, createdAt: 1))
            try db.insertRunOfOldSchema(
                Run(
                    id: id, projectId: "p-a", agentId: "claude-code", state: .completed,
                    cwd: "/work/a", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
                    changeStatus: .partial))
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.fromVersion == 10)
        #expect(second.migration.toVersion == SchemaVersion.current)
        let (status, carried) = try await second.read { db in
            (try db.run(id: id)?.changeStatus, try db.carriedInto(runId: id))
        }
        #expect(status == .partial)
        #expect(carried == nil)
        try await second.close()
    }
}
