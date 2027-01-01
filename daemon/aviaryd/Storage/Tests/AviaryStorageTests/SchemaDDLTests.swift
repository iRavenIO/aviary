import Foundation
import Testing

@testable import AviaryStorage

@Suite struct SchemaDDLTests {
    /// Repository root, found from this file's path.
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // AviaryStorageTests (folder)
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // Storage
            .deletingLastPathComponent()  // aviaryd
            .deletingLastPathComponent()  // daemon
            .deletingLastPathComponent()  // repository root
    }

    /// Parses `tests/fixtures/db/tables-13.10.txt`: `table col[:TYPE] col[:TYPE] ...`.
    private static func fixture() throws -> [(table: String, columns: [String])] {
        let url = repoRoot.appendingPathComponent("tests/fixtures/db/tables-13.10.txt")
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { line in
            let parts = line.split(separator: " ").map(String.init)
            return (parts[0], Array(parts.dropFirst()))
        }
    }

    private func migrated() throws -> SQLiteTestDatabase {
        let db = try SQLiteTestDatabase()
        try db.execute(Migration0001.sql)
        return db
    }

    @Test func schemaVersionIsTwentyTwo() {
        #expect(SchemaVersion.current == 25)
        #expect(Migration0001.version == 1)
        #expect(Migration0025.version == SchemaVersion.current)
    }

    @Test func everyTableAndColumnExists() throws {
        let db = try migrated()
        let expected = try Self.fixture()
        #expect(expected.count == 20)
        for entry in expected {
            let actual = try db.columns(of: entry.table)
            if entry.table == "events_fts" {
                // FTS5 declares no types.
                let names = actual.map { String($0.split(separator: ":")[0]) }
                #expect(names == entry.columns)
            } else {
                #expect(actual == entry.columns, "columns of \(entry.table)")
            }
        }
    }

    @Test func noUnexpectedTables() throws {
        let db = try migrated()
        let names = try db.rows(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'events_fts_%'"
        ).map { $0[0] }
        let expected = try Self.fixture().map(\.table)
        #expect(Set(names) == Set(expected))
    }

    @Test func compositePrimaryKeys() throws {
        let db = try migrated()
        let keys: [String: [String]] = [
            "app_state": ["key"],
            "events": ["runId", "id"],
            "connections": ["runId", "id"],
            "exchanges": ["runId", "id"],
            "drop_counters": ["runId", "kind"],
            "metrics": ["runId", "ts"],
            "logs": ["runId", "seq"],
            "checkpoints": ["runId", "n"],
            "changes": ["changesetId", "path"],
            "direct_changes": ["runId", "path"],
            "blob_refs": ["sha", "runId"],
            "runs": ["id"],
            "vms": ["id"],
        ]
        for (table, key) in keys {
            #expect(try db.primaryKey(of: table) == key, "key of \(table)")
        }
    }

    @Test func projectPathIsUnique() throws {
        let db = try migrated()
        let insert = "INSERT INTO projects (id, path, name, createdAt) VALUES"
        try db.execute("\(insert) ('p1', '/a', 'a', 1)")
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute("\(insert) ('p2', '/a', 'b', 2)")
        }
    }

    @Test func everyIndexExists() throws {
        let db = try migrated()
        let indexes = try db.rows(
            "SELECT tbl_name, name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%'"
        )
        let expected: [String: [String]] = [
            "events_runId_ts": ["runId", "ts"],
            "events_runId_kind": ["runId", "kind"],
            "connections_runId_name": ["runId", "name"],
            "exchanges_runId_host": ["runId", "host"],
            "runs_state": ["state"],
            "runs_projectId_startedAt": ["projectId", "startedAt"],
            "images_projectId_agentId_current": ["projectId", "agentId", "current"],
            "logs_runId_ts": ["runId", "ts"],
        ]
        #expect(Set(indexes.map { $0[1] }) == Set(expected.keys))
        for (name, columns) in expected {
            let info = try db.rows("PRAGMA index_info(\(name))").map { $0[2] }
            #expect(info == columns, "columns of \(name)")
        }
    }

    @Test func fullTextSearchWorks() throws {
        let db = try migrated()
        try db.execute(
            """
            INSERT INTO events_fts (runId, eventId, summary, content)
            VALUES ('run_1', 1, 'Edit src/main.swift', 'rewrote the parser'),
                   ('run_1', 2, 'Run tests', 'all green');
            """)
        let hits = try db.rows("SELECT eventId FROM events_fts WHERE events_fts MATCH 'parser'")
        #expect(hits == [["1"]])
        let summaryHits = try db.rows(
            "SELECT eventId FROM events_fts WHERE events_fts MATCH 'summary:tests'")
        #expect(summaryHits == [["2"]])
    }

    @Test func eventSummaryLimitAndEnumsAreEnforced() throws {
        let db = try migrated()
        let head = "INSERT INTO events (runId, id, ts, kind, source, trust, summary, status)"
        try db.execute("\(head) VALUES ('r', 1, 1, 'tool', 'host.vm', 'host', 'ok', 'ok')")
        let long = String(repeating: "x", count: 201)
        // 200 scalars of emoji (40 family sequences of 5 scalars each, 40 Swift characters).
        let family = "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let atLimit = String(repeating: family, count: 40)
        #expect(atLimit.count == 40 && atLimit.unicodeScalars.count == 200)
        try db.execute("\(head) VALUES ('r', 5, 5, 'tool', 'host.vm', 'host', '\(atLimit)', 'ok')")
        // One scalar more fails even though Swift still counts 41 characters.
        let over = atLimit + "\u{1F600}"
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute("\(head) VALUES ('r', 6, 6, 'tool', 'host.vm', 'host', '\(over)', 'ok')")
        }
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute("\(head) VALUES ('r', 2, 2, 'tool', 'host.vm', 'host', '\(long)', 'ok')")
        }
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute("\(head) VALUES ('r', 3, 3, 'bogus', 'host.vm', 'host', 's', 'ok')")
        }
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute("\(head) VALUES ('r', 1, 4, 'tool', 'host.vm', 'host', 'dup', 'ok')")
        }
    }

    @Test func imageBuildStatesAndKinds() throws {
        let db = try migrated()
        let head = "INSERT INTO image_builds (id, kind, trigger, state) VALUES"
        try db.execute("\(head) ('b1', 'base', 'manual', 'interrupted')")
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute("\(head) ('b2', 'base', 'manual', 'paused')")
        }
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute("\(head) ('b3', 'other', 'manual', 'queued')")
        }
    }

    @Test func applyingTwiceFailsCleanly() throws {
        let db = try migrated()
        #expect(throws: SQLiteTestDatabase.Failure.self) {
            try db.execute(Migration0001.sql)
        }
        // The first application is intact.
        #expect(try db.columns(of: "projects").count == 9)
    }
}
