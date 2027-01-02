import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// Migration 27 adds how far the trace of a run was sent.
@Suite struct Migration0027Tests {
    @Test func aMarkMovesAndGoesWithItsRun() async throws {
        #expect(Migration0027.version == 27 && Migrations.all[26].version == 27)
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let runs = ["run_01JD0000000000000000000002", "run_01JD0000000000000000000001"]
            .compactMap(RunID.init(rawValue:))
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(26)))
        try await first.write { db in
            try db.execute(
                sql: "INSERT INTO projects (id, path, name, createdAt) VALUES ('p', '/p', 'p', 1)")
            for run in runs {
                try db.execute(
                    sql: """
                        INSERT INTO runs (id, projectId, agentId, state, cwd, argv, profile,
                            filesystemMode, guestUser, guestPrivileged, networkMode, changeStatus,
                            snapshotTaken, gapCount, pinned)
                        VALUES (?, 'p', 'codex', 'running', '/p', '[]', 'x',
                            'isolated', 'agent', 0, 'open', 'none', 0, 0, 0)
                        """, arguments: [run.rawValue])
            }
        }
        try await first.close()

        let database = try AviaryDatabase(folder: folder)
        // A run from before the switch has no mark, so nothing of it is sent.
        #expect(try await database.read { try $0.openTraceMarks() }.isEmpty)
        try await database.write { db in
            for run in runs {
                try db.insertTraceMark(TraceMarkRow(run: run, level: "facts", address: "https://a"))
            }
        }
        #expect(try await database.read { try $0.openTraceMarks() }.map(\.run) == runs.reversed())
        var mark = TraceMarkRow(run: runs[0], level: "facts", address: "https://a")
        mark.sent = 7
        mark.dropped = 2
        try await database.write { [mark] in try $0.moveTraceMark(mark) }
        #expect(try await database.read { try $0.openTraceMarks() }.last == mark)
        #expect(try await database.read { try $0.droppedTraceEvents() } == 2)
        mark.finished = true
        try await database.write { [mark] in try $0.moveTraceMark(mark) }
        #expect(try await database.read { try $0.openTraceMarks() }.map(\.run) == [runs[1]])
        try await database.write { try $0.deletePlaceRun(runs[1]) }
        #expect(try await database.read { try $0.openTraceMarks() }.isEmpty)
        try await database.write { [mark] in try $0.moveTraceMark(mark) }
        try await database.close()
    }
}
