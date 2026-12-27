import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryRuns

// What the run's seal writer does with a chain
// that no longer checks, with keys that have not come yet, and with a storage fault.

@Suite struct RunSealFaultTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let keys: SealKeys
        let run: RunID

        init() async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-run-seal-faults-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: database)
            run = RunID(generator: ULIDGenerator())
            let row = Run(
                id: run, projectId: "p-abc123", agentId: "claude-code", state: .running,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            let run = run
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        """)
                try db.insertRun(row)
                for n in 0..<3 {
                    try db.appendEvent(
                        Event(
                            runId: run, id: 0, ts: Int64(100 + n), kind: .net,
                            source: .hostGateway, trust: .host, summary: "e\(n)", status: .ok))
                }
            }
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func count(_ sql: String) async throws -> Int {
            let run = run.rawValue
            return try await database.read {
                try Int.fetchOne($0, sql: sql, arguments: [run]) ?? 0
            }
        }
    }

    // Security negative: a record changed after the run's seal. The heartbeat
    // writes no seal; it writes `seal unavailable` that names the fault, and does not throw.
    @Test func aChangedChainIsNotSealedAndSaysSo() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let (run, keys) = (f.run, f.keys)
        try await f.database.write {
            try $0.sealHeads(run, keys: .ready(keys), ts: 1, atEnd: false)
        }
        try await f.database.write { db in
            for name in try String.fetchAll(
                db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'")
            {
                try db.execute(sql: "DROP TRIGGER \"\(name)\"")
            }
            try db.execute(
                sql: "UPDATE events SET hash = 'sha384:00' WHERE runId = ? AND id = 3",
                arguments: [run.rawValue])
            try db.appendEvent(
                Event(
                    runId: run, id: 0, ts: 200, kind: .net, source: .hostGateway, trust: .host,
                    summary: "late", status: .ok))
            try db.sealHeads(run, keys: .ready(keys), ts: 2, atEnd: false)
        }
        #expect(try await f.count("SELECT COUNT(*) FROM seals WHERE runId = ?") == 1)
        let reason = try await f.database.read { db in
            try String.fetchOne(
                db,
                sql: """
                    SELECT json_extract(attrs, '$.reason') FROM events WHERE runId = ?
                    AND json_extract(attrs, '$.sealUnavailable') = 1
                    """, arguments: [run.rawValue])
        }
        #expect(reason?.contains("history changed") == true)
    }

    // While the Keychain has not answered, nothing is sealed and nothing is noted.
    @Test func pendingKeysWriteNothing() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = f.run
        let before = try await f.count("SELECT COUNT(*) FROM events WHERE runId = ?")
        try await f.database.write { try $0.sealHeads(run, keys: .pending, ts: 1, atEnd: false) }
        #expect(try await f.count("SELECT COUNT(*) FROM seals WHERE runId = ?") == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM events WHERE runId = ?") == before)
    }

    // A run that ends while the keys are pending gets the note in
    // the install log, and no event after its end marker.
    @Test func pendingKeysAtTheEndNoteTheInstallLogOnly() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = f.run
        let before = try await f.count("SELECT COUNT(*) FROM events WHERE runId = ?")
        try await f.database.write { try $0.sealHeads(run, keys: .pending, ts: 1, atEnd: true) }
        #expect(try await f.count("SELECT COUNT(*) FROM seals WHERE runId = ?") == 0)
        #expect(try await f.count("SELECT COUNT(*) FROM events WHERE runId = ?") == before)
        let reason = try await f.database.read { db in
            try String.fetchOne(
                db,
                sql: """
                    SELECT json_extract(body, '$.reason') FROM install_log
                    WHERE kind = 'seal-unavailable'
                    """)
        }
        #expect(reason?.contains(run.rawValue) == true)
        // The entry names its run, once for each run, and a second call writes no second one.
        try await f.database.write { try $0.sealHeads(run, keys: .pending, ts: 2, atEnd: true) }
        let named = try await f.database.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM install_log
                    WHERE kind = 'seal-unavailable' AND run_id = ?
                    """, arguments: [run.rawValue])
        }
        #expect(named == 1)
    }

    // The markers go into every live run, and not into a run that has ended.
    @Test func sleepAndWakeMarkersGoIntoLiveRuns() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let run = f.run
        await SleepMarkers.write("sleep", ts: 50, database: f.database)
        await SleepMarkers.write("wake", ts: 60, database: f.database)
        let markers = try await f.database.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT json_extract(attrs, '$.marker') FROM events
                    WHERE runId = ? AND json_extract(attrs, '$.marker') IN ('sleep', 'wake')
                    ORDER BY id
                    """, arguments: [run.rawValue])
        }
        #expect(markers == ["sleep", "wake"])
    }

    // A storage fault (here a full database) is thrown, not swallowed, so the run's
    // move fails as a whole instead of going on in a rolled back transaction.
    @Test func aStorageFaultIsThrown() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        let (run, keys) = (f.run, f.keys)
        // The fault must come out of `sealHeads` itself, not only from the commit after it.
        let thrown = Mutex<(any Error)?>(nil)
        _ = try? await f.database.write { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            try db.execute(sql: "PRAGMA max_page_count = \(pages)")
            defer { try? db.execute(sql: "PRAGMA max_page_count = 1073741823") }
            do {
                try db.sealHeads(run, keys: .ready(keys), ts: 1, atEnd: false)
            } catch {
                thrown.withLock { $0 = error }
            }
        }
        let error = thrown.withLock { $0 }
        #expect((error as? DatabaseError)?.resultCode == .SQLITE_FULL)
    }
}
