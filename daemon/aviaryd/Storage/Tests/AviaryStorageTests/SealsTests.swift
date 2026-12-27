import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Stored seals, their heads, and reseal. Keys are
/// in memory; no test touches the Keychain.
@Suite struct SealsTests {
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
                for n in 0..<events {
                    try db.appendEvent(
                        Event(
                            runId: id, id: 0, ts: Int64(100 + n), kind: .net,
                            source: .hostGateway, trust: .host, summary: "e\(n)", status: .ok))
                }
            }
            return id.rawValue
        }

        /// Every byte of the events, the installation log and the seals, in order.
        func snapshot() async throws -> [[String]] {
            try await database.read { db in
                [
                    try Row.fetchAll(db, sql: "SELECT * FROM events ORDER BY runId, id")
                        .map(\.description),
                    try Row.fetchAll(db, sql: "SELECT * FROM install_log ORDER BY id")
                        .map(\.description),
                    try Row.fetchAll(db, sql: "SELECT * FROM seals ORDER BY id")
                        .map(\.description),
                ]
            }
        }
    }

    @Test func migrationSixteenMakesTheTable() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        #expect(Migration0016.version == 16 && Migrations.all[15].version == 16)
        let columns = try await f.database.read { db in
            try Row.fetchAll(db, sql: "PRAGMA table_info(seals)").map { $0["name"] as String }
        }
        #expect(columns == ["id", "scope", "runId", "head", "seq", "ts", "body"])
    }

    @Test func aRunSealNamesTheLastHashAndVerifies() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 3)
        let keys = f.keys
        let seal = try await f.database.write { db in
            try Seals.sealRun(run, keys: keys, ts: 900, in: db)
        }
        let last = try await f.database.read { db in
            try String.fetchOne(
                db, sql: "SELECT hash FROM events WHERE runId = ? ORDER BY id DESC LIMIT 1",
                arguments: [run])
        }
        #expect(seal?.head == last && seal?.seq == 3)
        let body = try Seal.verify(
            try #require(seal).body, policy: .hybrid, keys: keys.verifyingKeys)
        #expect(body.head == last && body.runId == run && body.ts == 900)
        // The device id is the installation's.
        let device = try await f.database.read {
            try String.fetchOne($0, sql: "SELECT deviceId FROM installation")
        }
        #expect(body.deviceId == device)
    }

    // Security negative: a seal over a head that is not the run's present head is refused, and
    // nothing is written.
    @Test func aSealOverAnotherHeadIsRefused() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 3)
        let other = try await f.run(events: 2)
        let keys = f.keys
        let earlier = try await f.database.read { db in
            try String.fetchOne(
                db, sql: "SELECT hash FROM events WHERE runId = ? AND id = 2", arguments: [run])
        }
        let otherHead = try await f.database.read { try Seals.runHead(other, in: $0) }
        let wrong = [
            SealHead(head: try #require(earlier), seq: 2),
            SealHead(head: try #require(earlier), seq: 3),
            try #require(otherHead),
            SealHead(head: "sha384:" + String(repeating: "0", count: 96), seq: 3),
        ]
        for head in wrong {
            await #expect(throws: SealWriteError.notTheHead) {
                try await f.database.write { db in
                    try Seals.append(runId: run, head: head, keys: keys, ts: 1, in: db)
                }
            }
        }
        // The install log refuses a stale head the same way.
        await #expect(throws: SealWriteError.notTheHead) {
            try await f.database.write { db in
                try Seals.append(
                    runId: nil, head: SealHead(head: InstallLog.genesis, seq: 0), keys: keys,
                    ts: 1, in: db)
            }
        }
        let count = try await f.database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM seals")
        }
        #expect(count == 0)
    }

    // Security negative: a run whose `chainHead` column was moved off its last event is not
    // sealed, so a seal never vouches for a head the chain does not end at.
    @Test func aMovedChainHeadIsNotSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 3)
        let keys = f.keys
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET chainHead = 'sha384:00' WHERE id = ?", arguments: [run])
        }
        await #expect(throws: SealWriteError.notTheHead) {
            try await f.database.write { try Seals.sealRun(run, keys: keys, ts: 1, in: $0) }
        }
    }

    // Security negative: reseal appends and never changes an earlier record or seal.
    @Test func resealAppendsAndKeepsEveryEarlierByte() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let first = try await f.run(events: 3)
        _ = try await f.run(events: 1)
        let keys = f.keys
        let initial = try await f.database.write { db in
            try Seals.sealRun(first, keys: keys, ts: 10, in: db)
            try Seals.sealInstall(keys: keys, ts: 10, in: db)
            return try Seals.stored(runId: first, in: db)
        }
        let before = try await f.snapshot()

        let wrote = try await f.database.write { try Seals.resealAll(keys: keys, ts: 20, in: $0) }
        #expect(wrote.sealed == 3 && wrote.skipped.isEmpty && wrote.installSkipped == nil)
        let after = try await f.snapshot()
        #expect(after[0] == before[0])
        #expect(after[1] == before[1])
        #expect(Array(after[2].prefix(before[2].count)) == before[2])
        #expect(after[2].count == before[2].count + 3)

        let stored = try await f.database.read { try Seals.stored(runId: first, in: $0) }
        #expect(stored.first == initial.first)
        #expect(stored.count == 2 && stored[1].head == stored[0].head && stored[1].ts == 20)
    }

    // Security negative: a stored seal can be neither changed nor removed.
    @Test func aStoredSealCannotBeChangedOrRemoved() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 1)
        let keys = f.keys
        try await f.database.write { _ = try Seals.sealRun(run, keys: keys, ts: 1, in: $0) }
        await #expect(throws: DatabaseError.self) {
            try await f.database.write { try $0.execute(sql: "UPDATE seals SET head = 'x'") }
        }
        await #expect(throws: DatabaseError.self) {
            try await f.database.write { try $0.execute(sql: "DELETE FROM seals") }
        }
        let count = try await f.database.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM seals")
        }
        #expect(count == 1)
    }

    // One event per run and one install entry until the next install seal.
    @Test func noteUnavailableWritesOncePerRunAndOnceUntilSealed() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = try await f.run(events: 1)
        let keys = f.keys
        try await f.database.write { db in
            for _ in 0..<3 { try Seals.noteUnavailable(runId: run, reason: "r", ts: 1, in: db) }
        }
        func counts() async throws -> (Int, Int) {
            try await f.database.read { db in
                (
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT COUNT(*) FROM events WHERE runId = ?
                            AND json_extract(attrs, '$.sealUnavailable') = 1
                            """, arguments: [run]) ?? 0,
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM install_log WHERE kind = 'seal-unavailable'")
                        ?? 0
                )
            }
        }
        #expect(try await counts() == (1, 1))
        try await f.database.write { db in
            try Seals.sealInstall(keys: keys, ts: 2, in: db)
            try Seals.noteUnavailable(runId: nil, reason: "again", ts: 3, in: db)
        }
        #expect(try await counts() == (1, 2))
    }

    // Migration 16 makes `install_log` again; every row keeps its bytes and the chain holds.
    @Test func migrationSixteenKeepsTheInstallLog() async throws {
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
        }
        let before = try await old.read { try InstallLog.entries(in: $0) }
        try await old.close()
        let new = try AviaryDatabase(folder: folder)
        let after = try await new.read { try InstallLog.entries(in: $0) }
        #expect(after == before)
        #expect(try await new.read { try InstallLog.verify(in: $0) } == nil)
        try await new.write { db in
            try InstallLog.append(
                kind: .sealUnavailable, runId: nil, body: ["reason": .string("x")], ts: 11, in: db)
        }
        #expect(try await new.read { try InstallLog.entries(in: $0) }.last?.id == 4)
        try await new.close()
    }
}
