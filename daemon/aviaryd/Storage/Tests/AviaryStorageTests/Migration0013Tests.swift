import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 13: the event kind `loss`, and the check of its attributes.
@Suite struct Migration0013Tests {
    private func run() -> Run {
        Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p-abc123", agentId: "claude-code",
            state: .completed, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
    }

    private func project() -> Project {
        Project(id: "p-abc123", path: "/work/p", name: "p", configValid: true, createdAt: 5)
    }

    private func event(_ run: Run, kind: EventKind, attrs: RecordJSON? = nil) -> Event {
        Event(
            runId: run.id, id: 0, ts: 10, kind: kind, source: .hostVM, trust: .host,
            summary: "x", status: .ok, attrs: attrs)
    }

    private func loss(_ what: String = "queue") -> RecordJSON {
        LossEvent.attrs(what: what, count: 3, fromTs: 5, toTs: 9, reason: "the queue was full")
    }

    @Test func migrationThirteenIsThirteenth() {
        #expect(Migration0013.version == 13)
        #expect(Migrations.all[12].version == 13)
        #expect(SchemaVersion.current == 24)
    }

    @Test func migrationFromTwelveKeepsEverythingAndTakesLoss() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(12)))
        let stored = run()
        let kinds: [EventKind] = [
            .system, .user, .context, .assistant, .tool, .process, .file, .net, .dns, .blocked,
            .checkpoint, .apply, .gap, .alert, .lifecycle, .advisor, .browser,
        ]
        try await first.write { db in
            try db.insertProject(project())
            try db.insertRunOfOldSchema(stored)
            for kind in kinds { _ = try db.appendEvent(event(stored, kind: kind)) }
        }
        // At schema 12 the store refuses the kind.
        await #expect(throws: (any Error).self) {
            try await first.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO events (runId, id, ts, kind, source, trust, summary, status)
                        VALUES (?, 99, 1, 'loss', 'host.vm', 'host', 'x', 'ok')
                        """, arguments: [stored.id.rawValue])
            }
        }
        let sql = "SELECT id, kind, prevHash, hash, summary FROM events ORDER BY id"
        let before = try await first.read { db in
            try Row.fetchAll(db, sql: sql).map { "\($0)" }
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.toVersion == SchemaVersion.current)
        let after = try await second.read { db in try Row.fetchAll(db, sql: sql).map { "\($0)" } }
        #expect(after == before)
        let indexes = try await second.read { db in
            try String.fetchAll(
                db,
                sql:
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'events' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            )
        }
        #expect(indexes == ["events_kind_ts", "events_runId_kind", "events_runId_ts"])
        try await second.write { db in
            _ = try db.appendEvent(event(stored, kind: .loss, attrs: loss()))
        }
        let rows = try await second.read { db in
            try db.eventsAfter(run: stored.id, afterId: 17, limit: 10)
        }
        #expect(rows.map(\.kind) == [.loss])
        #expect(rows.first?.attrs == loss())
        try await second.close()
    }

    @Test func everyKindOfLossIsStored() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let stored = run()
        try await database.write { db in
            try db.insertProject(project())
            try db.insertRunOfOldSchema(stored)
            for what in LossEvent.whatValues {
                _ = try db.appendEvent(event(stored, kind: .loss, attrs: loss(what)))
            }
        }
        #expect(
            LossEvent.whatValues
                == ["queue", "row", "blob", "capture", "drop-kinds", "unbound", "batch", "event"])
        try await database.close()
    }

    @Test func aBadLossEventIsRefusedAndNothingIsWritten() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let stored = run()
        try await database.write { db in
            try db.insertProject(project())
            try db.insertRunOfOldSchema(stored)
        }
        guard case .object(let good) = loss() else { return }
        func with(_ change: (inout [String: RecordJSON]) -> Void) -> RecordJSON {
            var members = good
            change(&members)
            return .object(members)
        }
        let bad: [(String, RecordJSON?)] = [
            ("no attrs", nil),
            ("not an object", .string("lost")),
            ("extra key", with { $0["note"] = .string("x") }),
            ("missing what", with { $0["what"] = nil }),
            ("missing reason", with { $0["reason"] = nil }),
            ("unknown what", with { $0["what"] = .string("everything") }),
            ("what not a string", with { $0["what"] = .int(1) }),
            ("zero count", with { $0["count"] = .int(0) }),
            ("count a string", with { $0["count"] = .string("3") }),
            ("times out of order", with { $0["fromTs"] = .int(20) }),
            ("negative time", with { $0["fromTs"] = .int(-1) }),
            ("empty reason", with { $0["reason"] = .string("") }),
        ]
        for (name, attrs) in bad {
            await #expect(throws: AviaryError.self, "\(name)") {
                try await database.write { db in
                    _ = try db.appendEvent(event(stored, kind: .loss, attrs: attrs))
                }
            }
        }
        let count = try await database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM events") ?? -1
        }
        #expect(count == 0)
        try await database.close()
    }

    /// Other kinds are not held to the loss shape.
    @Test func otherKindsKeepTheirFreeAttributes() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let stored = run()
        try await database.write { db in
            try db.insertProject(project())
            try db.insertRunOfOldSchema(stored)
            _ = try db.appendEvent(
                event(stored, kind: .lifecycle, attrs: .object(["anything": .bool(true)])))
        }
        try await database.close()
    }
}
