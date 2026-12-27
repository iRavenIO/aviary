import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 17 adds the install-log kind `export`, keeps every
/// row and the AUTOINCREMENT counter; `runExportData` reads what the verifier needs.
@Suite struct Migration0017Tests {
    @Test func migrationSeventeenIsLastAndTakesExport() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        #expect(Migration0017.version == 17 && Migrations.all[16].version == 17)
        let entry = try await database.write { db in
            try InstallLog.append(
                kind: .tombstone, runId: "run-a", body: .object([:]), ts: 10, in: db)
            return try InstallLog.append(
                kind: .export, runId: "run-a",
                body: .object(["file_sha384": .string("sha384:00")]), ts: 20, in: db)
        }
        #expect(entry.kind == .export && entry.id == 2)
        let fault = try await database.read { db in try InstallLog.verify(in: db) }
        #expect(fault == nil)
        // A kind that is not in the list is still refused.
        await #expect(throws: (any Error).self) {
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO install_log (kind, run_id, ts, body, hash, prev_hash)
                        VALUES ('other', NULL, 1, x'7b7d', 'h', 'p')
                        """)
            }
        }
        try await database.close()
    }

    @Test func theCounterOfRemovedLastRowsIsKept() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(16)))
        try await first.write { db in
            for n in 0..<3 {
                try InstallLog.append(
                    kind: .loss, runId: nil, body: .object([:]), ts: Int64(n), in: db)
            }
            try db.execute(sql: "DELETE FROM install_log WHERE id = 3")
        }
        try await first.close()
        let second = try AviaryDatabase(folder: folder)
        let next = try await second.write { db in
            try InstallLog.append(kind: .loss, runId: nil, body: .object([:]), ts: 9, in: db)
        }
        #expect(next.id == 4)
        try await second.close()
    }

    @Test func exportDataHoldsBytesHashSealsAndTheLog() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
        let id = RunID(generator: ULIDGenerator())
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            try db.insertRun(
                Run(
                    id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            for n in 0..<2 {
                try db.appendEvent(
                    Event(
                        runId: id, id: 0, ts: Int64(100 + n), kind: .net, source: .hostGateway,
                        trust: .host, summary: "e\(n)", status: .ok))
            }
            _ = try Seals.sealRun(id.rawValue, keys: keys, ts: 900, in: db)
        }
        let data = try await database.read { db in try db.runExportData(runId: id.rawValue) }
        #expect(data.live && data.records.count == 2 && data.existingRuns == [id.rawValue])
        for record in data.records {
            let bytes = try #require(record.bytes)
            #expect(CanonicalEvent.hash(bytes) == record.hash)
            #expect(record.columns.hash == record.hash)
        }
        #expect(data.seals.count == 1)
        #expect(!data.deviceId.isEmpty)
        #expect(data.installLog.contains { $0.kind == "key-made" })
        let none = try await database.read { db in try db.runExportData(runId: nil) }
        #expect(none.records.isEmpty && none.existingRuns == [id.rawValue])
        await #expect(throws: AviaryError.self) {
            try await database.read { db in try db.runExportData(runId: "run-none") }
        }
        try await database.close()
    }
}
