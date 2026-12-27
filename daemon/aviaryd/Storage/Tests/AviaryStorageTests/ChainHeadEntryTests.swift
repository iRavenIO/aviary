import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// The `run-head` entry and the tombstone carry the run's chain head, read in the same
/// transaction as the entry. Each test works in a fresh temporary home.
@Suite struct ChainHeadEntryTests {
    private struct Fixture {
        let home: URL
        let folder: DataFolder
        let database: AviaryDatabase
        let deleter: RunDelete

        init() throws {
            home = try makeTemporaryHome()
            folder = try DataFolder.open(home: home)
            database = try AviaryDatabase(folder: folder)
            deleter = RunDelete(database: database, store: BlobStore(folder: folder), data: folder)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        /// A completed run with `count` chained events.
        func run(events count: Int) async throws -> RunID {
            let id = RunID(generator: ULIDGenerator())
            let run = Run(
                id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            try await database.write { db in
                try db.insertRun(run)
                for index in 0..<count {
                    try db.appendEvent(
                        Event(
                            runId: id, id: 0, ts: Int64(index + 1), kind: .system,
                            source: .hostVM, trust: .host, summary: "e\(index)", status: .ok))
                }
            }
            return id
        }

        /// The run row's head and the id of the event that has its hash.
        func head(_ id: RunID) async throws -> (head: String?, seq: Int?) {
            try await database.read { db in
                let head = try String.fetchOne(
                    db, sql: "SELECT chainHead FROM runs WHERE id = ?", arguments: [id.rawValue])
                let seq = try Int.fetchOne(
                    db, sql: "SELECT MAX(id) FROM events WHERE runId = ?",
                    arguments: [id.rawValue])
                return (head, seq)
            }
        }

        func body(kind: String, _ id: RunID) async throws -> [String: Any] {
            let data = try await database.read { db in
                try Data.fetchOne(
                    db, sql: "SELECT body FROM install_log WHERE kind = ? AND run_id = ?",
                    arguments: [kind, id.rawValue])
            }
            let object = try JSONSerialization.jsonObject(with: try #require(data))
            return try #require(object as? [String: Any])
        }
    }

    @Test func theRunHeadEntryCarriesTheRunsHeadAndSeq() async throws {
        let f = try Fixture()
        let id = try await f.run(events: 3)
        try await f.database.write { db in
            try InstallLog.appendRunHead(
                runId: id.rawValue, state: "completed", startedAt: 1, endedAt: 2, in: db)
        }
        let row = try await f.head(id)
        let body = try await f.body(kind: "run-head", id)
        #expect(row.head != nil)
        #expect(body["chainHead"] as? String == row.head)
        #expect(body["headSeq"] as? Int == row.seq)
        #expect(body["legacy"] == nil)
        await f.remove()
    }

    @Test func theTombstoneCarriesTheHeadReadBeforeTheRowsGo() async throws {
        let f = try Fixture()
        let id = try await f.run(events: 4)
        let row = try await f.head(id)
        try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        let body = try await f.body(kind: "tombstone", id)
        #expect(body["chainHead"] as? String == row.head)
        #expect(body["headSeq"] as? Int == row.seq)
        #expect(body["eventCount"] as? Int == 4)
        await f.remove()
    }

    @Test func aLegacyRunSaysLegacyAndNothingElse() async throws {
        let f = try Fixture()
        let id = try await f.run(events: 2)
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET chained = 0, chainHead = NULL WHERE id = ?",
                arguments: [id.rawValue])
            try InstallLog.appendRunHead(
                runId: id.rawValue, state: "completed", startedAt: 1, endedAt: 2, in: db)
        }
        let body = try await f.body(kind: "run-head", id)
        #expect(body["legacy"] as? Bool == true)
        #expect(body["chainHead"] == nil)
        #expect(body["headSeq"] == nil)
        await f.remove()
    }

    @Test func aRunWithNoEventsIsLegacyToo() async throws {
        let f = try Fixture()
        let id = try await f.run(events: 0)
        try await f.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        let body = try await f.body(kind: "tombstone", id)
        #expect(body["legacy"] as? Bool == true)
        #expect(body["chainHead"] == nil)
        await f.remove()
    }
}

/// The installation device id is kept for one transaction only.
@Suite struct InstallationDeviceCacheTests {
    private func open() throws -> (URL, AviaryDatabase) {
        let home = try makeTemporaryHome()
        return (home, try AviaryDatabase(folder: DataFolder.open(home: home)))
    }

    @Test func aNewDeviceIdIsSeenByTheNextTransaction() async throws {
        let (home, database) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await database.write { try $0.installationDevice() }
        try await database.write { db in
            try db.execute(
                sql: "UPDATE installation SET deviceId = '00000000-0000-4000-8000-000000000001'")
        }
        let second = try await database.write { try $0.installationDevice() }
        #expect(first != nil)
        #expect(second == "00000000-0000-4000-8000-000000000001")
        try await database.close()
    }

    @Test func theValueDoesNotSurviveARollbackOrAChangeInTheSameTransaction() async throws {
        let (home, database) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        struct Undo: Error {}
        let original = try await database.write { try $0.installationDevice() }
        do {
            try await database.write { db in
                // Update first, then read (the new id is cached), then roll back.
                try db.execute(
                    sql: "UPDATE installation SET deviceId = '00000000-0000-4000-8000-000000000002'"
                )
                #expect(try db.installationDevice() == "00000000-0000-4000-8000-000000000002")
                throw Undo()
            }
        } catch is Undo {}
        #expect(try await database.write { try $0.installationDevice() } == original)
        try await database.close()
    }

    @Test func aDroppedInstallationTableIsNotRemembered() async throws {
        let (home, database) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try await database.write { try $0.installationDevice() }
        try await database.write { try $0.execute(sql: "ALTER TABLE installation RENAME TO gone") }
        #expect(try await database.write { try $0.installationDevice() } == nil)
        try await database.close()
    }
}
