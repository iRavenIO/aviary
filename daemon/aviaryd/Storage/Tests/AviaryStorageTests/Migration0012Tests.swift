import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 12: the event kind `browser`.
@Suite struct Migration0012Tests {
    private func run() -> Run {
        Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p-abc123", agentId: "claude-code",
            state: .completed, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
    }

    private func project() -> Project {
        Project(id: "p-abc123", path: "/work/p", name: "p", configValid: true, createdAt: 5)
    }

    private func event(_ run: Run, kind: EventKind) -> Event {
        Event(
            runId: run.id, id: 0, ts: 10, kind: kind, source: .hostVM, trust: .host,
            summary: "x", status: .ok)
    }

    @Test func migrationTwelveIsTwelfth() {
        #expect(Migration0012.version == 12)
        #expect(Migrations.all[11].version == 12)
    }

    /// At schema 11 the store refuses the kind; after migration 12 it takes it, and the older
    /// rows, their order and the three indexes are kept.
    @Test func migrationFromElevenKeepsEventsAndTakesBrowser() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let upToEleven = Array(Migrations.all.prefix(11))
        let first = try AviaryDatabase(folder: folder, migrations: upToEleven)
        let stored = run()
        try await first.write { db in
            try db.insertProject(project())
            try db.insertRunOfOldSchema(stored)
            _ = try db.appendEvent(event(stored, kind: .lifecycle))
            _ = try db.appendEvent(event(stored, kind: .system))
            _ = try db.appendEvent(event(stored, kind: .advisor))
        }
        await #expect(throws: (any Error).self) {
            try await first.write { db in _ = try db.appendEvent(event(stored, kind: .browser)) }
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.toVersion == SchemaVersion.current)
        try await second.write { db in _ = try db.appendEvent(event(stored, kind: .browser)) }
        let rows = try await second.read { db in
            try db.eventsAfter(run: stored.id, afterId: 0, limit: 10)
        }
        #expect(rows.map(\.kind) == [.lifecycle, .system, .advisor, .browser])
        #expect(rows.map(\.id) == [1, 2, 3, 4])
        let indexes = try await second.read { db in
            try String.fetchAll(
                db,
                sql:
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'events' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            )
        }
        #expect(indexes == ["events_kind_ts", "events_runId_kind", "events_runId_ts"])
        // A kind outside the list is still refused by the store.
        await #expect(throws: (any Error).self) {
            try await second.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO events (runId, id, ts, kind, source, trust, summary, status)
                        VALUES (?, 99, 1, 'browse', 'host.vm', 'host', 'x', 'ok')
                        """, arguments: [stored.id.rawValue])
            }
        }
        try await second.close()
    }
    /// Negative: rows of every older kind keep their ids, hashes and order
    /// through migration 12, and `events_kind_ts` is made again.
    @Test func migrationTwelveKeepsTheHashChain() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(11)))
        let stored = run()
        let kinds: [EventKind] = [
            .system, .user, .context, .assistant, .tool, .process, .file, .net, .dns, .blocked,
            .checkpoint, .apply, .gap, .alert, .lifecycle, .advisor,
        ]
        try await first.write { db in
            try db.insertProject(project())
            try db.insertRunOfOldSchema(stored)
            for kind in kinds { _ = try db.appendEvent(event(stored, kind: kind)) }
        }
        let sql = "SELECT id, kind, prevHash, hash FROM events ORDER BY id"
        let before = try await first.read { db in
            try Row.fetchAll(db, sql: sql).map {
                "\($0["id"] as Int) \($0["kind"] as String) \($0["prevHash"] as String?) \($0["hash"] as String?)"
            }
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        let after = try await second.read { db in
            try Row.fetchAll(db, sql: sql).map {
                "\($0["id"] as Int) \($0["kind"] as String) \($0["prevHash"] as String?) \($0["hash"] as String?)"
            }
        }
        #expect(before.count == kinds.count)
        #expect(after == before)
        let index = try await second.read { db in
            try String.fetchOne(
                db,
                sql:
                    "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'events_kind_ts'"
            )
        }
        #expect(index?.contains("(kind, ts)") == true)
        try await second.close()
    }
}
