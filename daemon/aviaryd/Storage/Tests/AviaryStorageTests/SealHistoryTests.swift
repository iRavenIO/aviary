import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Seal history faults and the gaps found later. Keys are in memory; no
/// test touches the Keychain.
@Suite struct SealHistoryTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let keys: SealKeys

        init() async throws {
            home = try makeTemporaryHome()
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func run(events: Int) async throws -> String {
            let id = RunID(generator: ULIDGenerator())
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5) ON CONFLICT (id) DO NOTHING
                        """)
                try db.insertRun(
                    Run(
                        id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
                for n in 0..<events { try Self.event(id.rawValue, n, in: db) }
            }
            return id.rawValue
        }

        static func event(_ run: String, _ n: Int, in db: GRDB.Database) throws {
            try db.appendEvent(
                Event(
                    runId: RunID(rawValue: run)!, id: 0, ts: Int64(100 + n), kind: .net,
                    source: .hostGateway, trust: .host, summary: "e\(n)", status: .ok))
        }
    }

    /// What another process of the same user can do: drop every trigger.
    private static func dropTriggers(in db: GRDB.Database) throws {
        for name in try String.fetchAll(
            db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'")
        {
            try db.execute(sql: "DROP TRIGGER \"\(name)\"")
        }
    }

    // Security negative : a sealed record rewritten with a consistent chain, then a
    // new record after it. The daemon refuses to sign the new head.
    @Test func aRewrittenSealedRecordIsNeverSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 3)
        let keys = f.keys
        try await f.database.write { _ = try Seals.sealRun(run, keys: keys, ts: 1, in: $0) }
        try await f.database.write { db in
            try Self.dropTriggers(in: db)
            let bytes = try #require(
                try Data.fetchOne(
                    db, sql: "SELECT canonical FROM events WHERE runId = ? AND id = 3",
                    arguments: [run]))
            let text = String(decoding: bytes, as: UTF8.self).replacingOccurrences(
                of: "\"e2\"", with: "\"eZ\"")
            let forged = Data(text.utf8)
            let hash = CanonicalEvent.hash(forged)
            try db.execute(
                sql: """
                    UPDATE events SET canonical = ?, hash = ?, summary = 'eZ'
                    WHERE runId = ? AND id = 3
                    """, arguments: [forged, hash, run])
            try db.execute(
                sql: "UPDATE runs SET chainHead = ? WHERE id = ?", arguments: [hash, run])
            try Fixture.event(run, 3, in: db)
        }
        await #expect(throws: SealWriteError.self) {
            try await f.database.write { try Seals.sealRun(run, keys: keys, ts: 2, in: $0) }
        }
        let count = try await f.database.read { try Seals.stored(runId: run, in: $0).count }
        #expect(count == 1)
    }

    // Security negative : the same for the installation log.
    @Test func aRewrittenSealedInstallEntryIsNeverSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let keys = f.keys
        try await f.database.write { db in
            try InstallLog.append(
                kind: .tombstone, runId: "r1", body: ["n": .number(1)], ts: 10, in: db)
            _ = try Seals.sealInstall(keys: keys, ts: 1, in: db)
        }
        try await f.database.write { db in
            try Self.dropTriggers(in: db)
            let id = try #require(try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM install_log"))
            let body = Data(#"{"kind":"tombstone","n":2,"run_id":"r1","ts":10}"#.utf8)
            try db.execute(
                sql: "UPDATE install_log SET body = ?, hash = ? WHERE id = ?",
                arguments: [body, InstallLog.hash(of: body), id])
            try InstallLog.append(
                kind: .tombstone, runId: "r2", body: ["n": .number(3)], ts: 11, in: db)
        }
        await #expect(throws: SealWriteError.self) {
            try await f.database.write { try Seals.sealInstall(keys: keys, ts: 2, in: $0) }
        }
    }

    // A head that is already sealed is not sealed again (an idle run writes nothing).
    @Test func anUnchangedHeadIsNotSealedAgain() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 2)
        let keys = f.keys
        let wrote = try await f.database.write { db in
            [
                try Seals.sealRun(run, keys: keys, ts: 1, in: db) != nil,
                try Seals.sealInstall(keys: keys, ts: 1, in: db) != nil,
                try Seals.sealRun(run, keys: keys, ts: 2, in: db) != nil,
                try Seals.sealInstall(keys: keys, ts: 2, in: db) != nil,
            ]
        }
        #expect(wrote == [true, true, false, false])
    }

    // One bad run is skipped with its reason; the others and the install log are
    // sealed.
    @Test func resealSkipsABadRunAndSealsTheRest() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let good = try await f.run(events: 2)
        let bad = try await f.run(events: 2)
        let keys = f.keys
        try await f.database.write { db in
            try db.execute(sql: "UPDATE runs SET chainHead = 'x' WHERE id = ?", arguments: [bad])
        }
        let result = try await f.database.write { try Seals.resealAll(keys: keys, ts: 5, in: $0) }
        #expect(result.sealed == 2)
        #expect(result.skipped.map(\.runId) == [bad])
        #expect(result.installSkipped == nil)
        let goodSeals = try await f.database.read { try Seals.stored(runId: good, in: $0).count }
        #expect(goodSeals == 1)
    }

    // Security negative: a sealed run whose events are removed and whose
    // mark is cleared does not read as legacy, and is never sealed again.
    @Test func aSealedRunCannotBeDowngradedToLegacy() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 2)
        let keys = f.keys
        try await f.database.write { _ = try Seals.sealRun(run, keys: keys, ts: 1, in: $0) }
        try await f.database.write { db in
            try Self.dropTriggers(in: db)
            try db.execute(sql: "DELETE FROM events WHERE runId = ?", arguments: [run])
            try db.execute(
                sql: "UPDATE runs SET chained = 0, chainHead = NULL WHERE id = ?", arguments: [run])
        }
        let fault = try await f.database.read {
            try $0.verifyEventChain(runId: RunID(rawValue: run)!)
        }
        #expect(fault == .chainRemoved)
        await #expect(throws: SealWriteError.self) {
            try await f.database.write { try Seals.sealRun(run, keys: keys, ts: 2, in: $0) }
        }
    }

    // A `blobs` member that is not a string no longer refuses the event;
    // the map moves to a blob and the chain holds.
    @Test func blobsThatAreNotStringsAreStillChained() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 1)
        try await f.database.write { db in
            try db.appendEvent(
                Event(
                    runId: RunID(rawValue: run)!, id: 0, ts: 200, kind: .net,
                    source: .hostGateway, trust: .host, summary: "b", status: .ok,
                    blobs: .object(["body": .int(1)])))
        }
        let fault = try await f.database.read {
            try $0.verifyEventChain(runId: RunID(rawValue: run)!)
        }
        #expect(fault == nil)
        let count = try await f.database.read {
            try Int.fetchOne(
                $0, sql: "SELECT COUNT(*) FROM events WHERE runId = ? AND canonical IS NOT NULL",
                arguments: [run])
        }
        #expect(count == 2)
    }

    // Migration 16 keeps the AUTOINCREMENT counter, so the id of a removed last row
    // is never given again.
    @Test func migrationSixteenKeepsTheIdCounter() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let old = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(15)))
        try await old.write { db in
            for n in 1...3 {
                try InstallLog.append(
                    kind: .tombstone, runId: "r\(n)", body: ["n": .number(Double(n))], ts: 10,
                    in: db)
            }
            try Self.dropTriggers(in: db)
            try db.execute(sql: "DELETE FROM install_log WHERE id = 3")
        }
        try await old.close()
        let new = try AviaryDatabase(folder: folder)
        try await new.write { db in
            try InstallLog.append(
                kind: .sealUnavailable, runId: nil, body: ["reason": .string("x")], ts: 11, in: db)
        }
        let last = try await new.read { try InstallLog.entries(in: $0) }.last?.id
        #expect(last == 4)
        try await new.close()
    }
}
