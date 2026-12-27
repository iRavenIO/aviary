import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// The installation-level log and its chain.
@Suite struct InstallLogTests {
    private func open() throws -> (AviaryDatabase, URL) {
        let home = try makeTemporaryHome()
        return (try AviaryDatabase(folder: DataFolder.open(home: home)), home)
    }

    private func add(_ db: AviaryDatabase, _ count: Int) async throws {
        try await db.write { conn in
            for n in 1...count {
                try InstallLog.append(
                    kind: .tombstone, runId: "r\(n)", body: ["n": .number(Double(n))],
                    ts: 100 + Int64(n),
                    in: conn)
            }
        }
    }

    /// The daemon reads a body as strictly as the verifier. A name written twice, or an
    /// event record as a body, is a changed entry even when its hash fits.
    @Test(arguments: [
        #"{"kind":"tombstone","kind":"tombstone","#, #"{"kind":"tombstone","seq":1,"#,
        #"{"kind":"tombstone","schema":"aviary-event/v1","#,
    ])
    func aBodyTheVerifierRefusesIsAFaultHereToo(start: String) async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 2)
        #expect(try await db.read { try InstallLog.verify(in: $0) } == nil)
        let body: Data = try #require(
            try await db.read {
                try Data.fetchOne($0, sql: "SELECT body FROM install_log WHERE id = 2")
            })
        let made = Data(
            String(decoding: body, as: UTF8.self)
                .replacingOccurrences(of: #""kind":"tombstone","#, with: "")
                .replacingOccurrences(of: "{", with: start).utf8)
        try await db.write { conn in
            for name in try String.fetchAll(
                conn, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'")
            {
                try conn.execute(sql: "DROP TRIGGER \"\(name)\"")
            }
            try conn.execute(
                sql: "UPDATE install_log SET body = ?, hash = ? WHERE id = 2",
                arguments: [made, CanonicalEvent.hash(made)])
        }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 2))
    }

    @Test func migrationFourteenMakesTheTable() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(Migration0014.version == 14)
        #expect(Migrations.all[13].version == 14)
        #expect(try await db.schemaVersion() == SchemaVersion.current)
        let columns = try await db.read { conn in
            try Row.fetchAll(conn, sql: "PRAGMA table_info(install_log)").map {
                $0["name"] as String
            }
        }
        #expect(columns == ["id", "kind", "run_id", "ts", "body", "hash", "prev_hash"])
    }

    @Test func entriesChainAndKeepCanonicalBodies() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 3)
        let entries = try await db.read { try InstallLog.entries(in: $0) }
        #expect(entries.map(\.id) == [1, 2, 3])
        #expect(entries[0].prevHash == InstallLog.genesis)
        #expect(entries[1].prevHash == entries[0].hash)
        #expect(entries[2].prevHash == entries[1].hash)
        #expect(
            entries[0].body
                == Data(#"{"kind":"tombstone","n":1,"run_id":"r1","ts":101}"#.utf8))
        #expect(entries[0].hash == InstallLog.hash(of: entries[0].body))
        #expect(entries[0].hash.hasPrefix("sha384:") && entries[0].hash.count == 7 + 96)
        #expect(try await db.read { try InstallLog.verify(in: $0) } == nil)
    }

    @Test func aLossEntryWithNoRunIsAccepted() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try await db.write { conn in
            try InstallLog.append(kind: .loss, runId: nil, body: ["what": "unbound"], in: conn)
        }
        let entries = try await db.read { try InstallLog.entries(in: $0) }
        #expect(entries.count == 1 && entries[0].kind == .loss && entries[0].runId == nil)
    }

    @Test func aRemovedRowIsFound() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 4)
        try await db.write { try $0.execute(sql: "DELETE FROM install_log WHERE id = 2") }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .missing(id: 2))
    }

    @Test func aRemovedFirstRowIsFound() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 2)
        try await db.write { try $0.execute(sql: "DELETE FROM install_log WHERE id = 1") }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .missing(id: 1))
    }

    @Test func aChangedBodyIsFound() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 3)
        try await db.write {
            try $0.execute(
                sql: "UPDATE install_log SET body = ? WHERE id = 2",
                arguments: [Data(#"{"n":9}"#.utf8)])
        }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 2))
    }

    @Test func aChangedBodyWithItsHashMadeAgainBreaksTheNextLink() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 3)
        let body = Data(#"{"kind":"tombstone","n":9,"run_id":"r2","ts":102}"#.utf8)
        try await db.write {
            try $0.execute(
                sql: "UPDATE install_log SET body = ?, hash = ? WHERE id = 2",
                arguments: [body, InstallLog.hash(of: body)])
        }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 3))
    }

    // Security negative: a middle entry rewritten with
    // its hash made again and the next row's `prev_hash` column fixed up. The next row's body
    // still carries the old link, so the rewrite is found.
    @Test func aRewrittenMiddleEntryWithAFixedUpLinkIsFound() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 4)
        let entries = try await db.read { try InstallLog.entries(in: $0) }
        #expect(entries[1].body.range(of: Data(#""prev_hash":"#.utf8)) != nil)
        let body = Data(
            #"{"kind":"tombstone","n":9,"prev_hash":"\#(entries[0].hash)","run_id":"r2","ts":102}"#
                .utf8)
        let digest = InstallLog.hash(of: body)
        try await db.write {
            try $0.execute(
                sql: "UPDATE install_log SET body = ?, hash = ? WHERE id = 2",
                arguments: [body, digest])
            try $0.execute(
                sql: "UPDATE install_log SET prev_hash = ? WHERE id = 3", arguments: [digest])
        }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 3))
    }

    /// Writes `count` entries in the form of the 0.5.4 preview: no `prev_hash` in the body.
    private func addOldForm(_ db: AviaryDatabase, _ count: Int) async throws {
        try await db.write { conn in
            var previous = InstallLog.genesis
            for n in 1...count {
                let body = Data(
                    #"{"kind":"tombstone","n":\#(n),"run_id":"o\#(n)","ts":\#(100 + n)}"#.utf8)
                let digest = InstallLog.hash(of: body)
                try conn.execute(
                    sql: """
                        INSERT INTO install_log (kind, run_id, ts, body, hash, prev_hash)
                        VALUES ('tombstone', ?, ?, ?, ?, ?)
                        """, arguments: ["o\(n)", 100 + n, body, digest, previous])
                previous = digest
            }
        }
    }

    // A log that starts with entries written before the change still verifies, and the
    // entries after them carry the link.
    @Test func aLogThatStartsWithOldFormEntriesVerifies() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await addOldForm(db, 3)
        try await add(db, 2)
        #expect(try await db.read { try InstallLog.verify(in: $0) } == nil)
        let entries = try await db.read { try InstallLog.entries(in: $0) }
        #expect(entries[3].body.range(of: Data(#""prev_hash":"#.utf8)) != nil)
    }

    // Security negative: an entry without `prev_hash` after one that has it is found.
    @Test func anOldFormEntryAfterANewOneIsFound() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 3)
        let entries = try await db.read { try InstallLog.entries(in: $0) }
        let body = Data(#"{"kind":"tombstone","n":3,"run_id":"r3","ts":103}"#.utf8)
        try await db.write {
            try $0.execute(
                sql: "UPDATE install_log SET body = ?, hash = ? WHERE id = 3",
                arguments: [body, InstallLog.hash(of: body)])
        }
        #expect(entries[2].prevHash == entries[1].hash)
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 3))
    }

    @Test func aFailedTransactionLeavesNoEntry() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        struct Boom: Error {}
        await #expect(throws: Boom.self) {
            try await db.write { conn in
                try InstallLog.append(kind: .keyMade, runId: nil, body: ["k": 1], in: conn)
                throw Boom()
            }
        }
        #expect(try await db.read { try InstallLog.entries(in: $0) }.isEmpty)
    }

    @Test func aBadKindIsRefused() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        await #expect(throws: (any Error).self) {
            try await db.write {
                try $0.execute(
                    sql: """
                        INSERT INTO install_log (kind, ts, body, hash, prev_hash)
                        VALUES ('other', 1, x'7b7d', 'h', 'p')
                        """)
            }
        }
    }

    @Test func aChangedKindColumnAloneIsFound() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 3)
        try await db.write {
            try $0.execute(sql: "UPDATE install_log SET kind = 'loss' WHERE id = 2")
        }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 2))
    }

    @Test func aChangedRunIdOrTsColumnAloneIsFound() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        try await add(db, 3)
        try await db.write {
            try $0.execute(sql: "UPDATE install_log SET run_id = NULL WHERE id = 3")
        }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 3))
        try await db.write {
            try $0.execute(sql: "UPDATE install_log SET run_id = 'r3' WHERE id = 3")
            try $0.execute(sql: "UPDATE install_log SET ts = 1 WHERE id = 1")
        }
        #expect(try await db.read { try InstallLog.verify(in: $0) } == .changed(id: 1))
    }
}

/// The `policy` kind and the entry only on a change of digest (migration 18).
@Suite struct InstallLogPolicyTests {
    @Test func aPolicyEntryIsWrittenOnlyWhenTheDigestChanges() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        #expect(Migration0018.version == 18 && Migrations.all[17].version == 18)
        let a = PolicyLogStamp(id: "acme", version: 1, source: "system", sha384: "sha-a")
        let results = try await database.write { db in
            [
                try InstallLog.appendPolicyIfChanged(nil, ts: 1, in: db) != nil,
                try InstallLog.appendPolicyIfChanged(a, ts: 2, in: db) != nil,
                try InstallLog.appendPolicyIfChanged(a, ts: 3, in: db) != nil,
                try InstallLog.appendPolicyIfChanged(nil, ts: 4, in: db) != nil,
                try InstallLog.appendPolicyIfChanged(nil, ts: 5, in: db) != nil,
            ]
        }
        #expect(results == [false, true, false, true, false])
        #expect(try await database.read { try InstallLog.verify(in: $0) } == nil)
        // ADR 0015: the same first document beside another second one is another policy.
        @Sendable func merged(_ second: String, fetched: Int64) -> PolicyLogStamp {
            PolicyLogStamp(
                id: "acme", version: 1, source: "server", sha384: "sha-s", fetchedAt: fetched,
                layers: [
                    PolicyLogStamp(id: "acme", version: 1, source: "server", sha384: "sha-s"),
                    PolicyLogStamp(id: "admin", version: 1, source: "system", sha384: second),
                ])
        }
        let layered = try await database.write { db in
            [
                try InstallLog.appendPolicyIfChanged(merged("m1", fetched: 1), ts: 6, in: db)
                    != nil,
                try InstallLog.appendPolicyIfChanged(merged("m1", fetched: 2), ts: 7, in: db)
                    != nil,
                try InstallLog.appendPolicyIfChanged(merged("m2", fetched: 2), ts: 8, in: db)
                    != nil,
            ]
        }
        #expect(layered == [true, false, true])
        #expect(try await database.read { try InstallLog.verify(in: $0) } == nil)
        let tooBig = PolicyLogStamp(id: "x", version: 1 << 54, source: "system", sha384: "z")
        await #expect(throws: (any Error).self) {
            try await database.write { db in
                try InstallLog.appendPolicyIfChanged(tooBig, in: db)
            }
        }
        try await database.close()
    }
}
