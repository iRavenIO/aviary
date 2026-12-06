import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 7 (amendment C45): the event kind `advisor`.
@Suite struct Migration0007Tests {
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

    @Test func migrationSevenIsSeventh() {
        #expect(Migration0007.version == 7)
        #expect(Migrations.all[6].version == 7)
    }

    /// At schema 6 the store refuses the kind; after migration 7 it takes it, and the older
    /// rows, their order and the indexes are kept.
    @Test func migrationFromSixKeepsEventsAndTakesAdvisor() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let upToSix = Array(Migrations.all.prefix(6))
        let first = try AviaryDatabase(folder: folder, migrations: upToSix)
        let stored = run()
        try await first.write { db in
            try db.insertProject(project())
            try db.insertRun(stored)
            _ = try db.appendEvent(event(stored, kind: .lifecycle))
            _ = try db.appendEvent(event(stored, kind: .system))
        }
        await #expect(throws: (any Error).self) {
            try await first.write { db in _ = try db.appendEvent(event(stored, kind: .advisor)) }
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.toVersion == SchemaVersion.current)
        try await second.write { db in _ = try db.appendEvent(event(stored, kind: .advisor)) }
        let rows = try await second.read { db in
            try db.eventsAfter(run: stored.id, afterId: 0, limit: 10)
        }
        #expect(rows.map(\.kind) == [.lifecycle, .system, .advisor])
        #expect(rows.map(\.id) == [1, 2, 3])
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
                        VALUES (?, 99, 1, 'advice', 'host.vm', 'host', 'x', 'ok')
                        """, arguments: [stored.id.rawValue])
            }
        }
        try await second.close()
    }
}
