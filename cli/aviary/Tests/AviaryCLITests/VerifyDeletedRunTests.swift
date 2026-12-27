import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import aviary

/// P2-fix 10: `aviary verify` reads a deleted run through its tombstone, its run-head entry and
/// its kept seals, and the whole-log check compares each tombstone with its run-head entry. The
/// tests go through the daemon's read (`runExportData`) and the CLI's input builder
/// (`LogExportFile.input`), the path `aviary verify` takes.
@Suite struct VerifyDeletedRunTests {
    private struct World {
        let home: URL
        let database: AviaryDatabase
        let keys: SealKeys
        let deleter: RunDelete

        init() async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-verify-del-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let folder = try DataFolder.open(home: home)
            database = try AviaryDatabase(folder: folder)
            keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
            deleter = RunDelete(database: database, store: BlobStore(folder: folder), data: folder)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        /// An ended run with four chained events, a run-head entry and a seal at its end.
        func endedRun() async throws -> RunID {
            let id = RunID(generator: ULIDGenerator())
            let run = Run(
                id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            let keys = keys
            try await database.write { db in
                try db.insertRun(run)
                for index in 0..<4 {
                    try db.appendEvent(
                        Event(
                            runId: id, id: 0, ts: Int64(index + 1), kind: .system,
                            source: .hostVM, trust: .host, summary: "e\(index)", status: .ok))
                }
                try InstallLog.appendRunHead(
                    runId: id.rawValue, state: "completed", startedAt: 1, endedAt: 5, in: db)
                try Seals.sealRun(id.rawValue, keys: keys, ts: 6, in: db)
                try Seals.sealInstall(keys: keys, ts: 6, in: db)
            }
            return id
        }

        /// Sets the run row's head to its event `seq`, so the tombstone is made with that head.
        func pointHead(of id: RunID, at seq: Int) async throws {
            try await database.write { db in
                let hash = try String.fetchOne(
                    db, sql: "SELECT hash FROM events WHERE runId = ? AND id = ?",
                    arguments: [id.rawValue, seq])
                try db.execute(
                    sql: "UPDATE runs SET chainHead = ? WHERE id = ?",
                    arguments: [hash, id.rawValue])
            }
        }

        func verify(_ runId: String?) async throws -> LogVerification {
            let keys = keys
            let reply = try await database.read { db -> ExportRunReply in
                let data = try db.runExportData(runId: runId)
                return ExportRunReply(
                    runId: runId ?? "", deviceId: data.deviceId, live: data.live, now: 100,
                    records: data.records, seals: data.seals, installLog: data.installLog,
                    existingRuns: data.existingRuns, keys: LogKeysReply(keys.verifyingKeys))
            }
            return LogVerifier.verify(LogExportFile.input(from: reply, policy: .hybrid))
        }
    }

    @Test func aDeletedRunVerifiesFromItsTombstoneAndKeptSeals() async throws {
        let w = try await World()
        let id = try await w.endedRun()
        try await w.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        let result = try await w.verify(id.rawValue)
        #expect(result.faults == [], "\(result.faults)")
        // The whole-log check keeps the installation log's faults only, as `aviary verify` does.
        let whole = VerifyCommand.installOnly(try await w.verify(nil))
        #expect(whole == [], "\(whole)")
        await w.remove()
    }

    @Test func aRunThatNeverExistedIsStillNotFound() async throws {
        let w = try await World()
        await #expect(throws: AviaryError.self) {
            _ = try await w.verify("run_01HZ0000000000000000000000")
        }
        await w.remove()
    }

    @Test func aKeptSealAboveTheTombstonesHeadIsAFault() async throws {
        let w = try await World()
        let id = try await w.endedRun()
        try await w.pointHead(of: id, at: 3)
        try await w.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        let result = try await w.verify(id.rawValue)
        #expect(result.faults.map(\.kind).contains(.chainHead), "\(result.faults)")
        await w.remove()
    }

    @Test func theAllRunsCheckKeepsARunHeadThatDisagreesWithItsEvents() async throws {
        let w = try await World()
        let id = try await w.endedRun()
        try await w.database.write { db in
            // Whoever can write the file can drop the triggers that guard the events.
            let guards = try String.fetchAll(
                db,
                sql: """
                    SELECT name FROM sqlite_master
                    WHERE type = 'trigger' AND tbl_name = 'events'
                    """)
            for name in guards { try db.execute(sql: "DROP TRIGGER \"\(name)\"") }
            try db.execute(
                sql: """
                    UPDATE events
                    SET hash = (SELECT hash FROM events WHERE runId = ? AND id = 3)
                    WHERE runId = ? AND id = 4
                    """,
                arguments: [id.rawValue, id.rawValue])
        }
        // `aviary verify` without a run drops a run's installation-log faults: this one stays.
        let kept = try await w.verify(id.rawValue).faults.filter { !VerifyCommand.isInstall($0) }
        #expect(kept.map(\.kind).contains(.chainHead), "\(kept)")
        await w.remove()
    }

    @Test func theWholeLogCheckFindsATombstoneThatDisagreesWithItsRunHead() async throws {
        let w = try await World()
        let id = try await w.endedRun()
        try await w.pointHead(of: id, at: 2)
        try await w.deleter.delete(id, authorisedBy: DeleteRunRequest.adminRight)
        // `aviary verify` without a run: the install log alone.
        let result = VerifyCommand.installOnly(try await w.verify(nil))
        #expect(result.map(\.kind).contains(.chainHead), "\(result)")
        await w.remove()
    }
}
