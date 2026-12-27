import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// Migration 20 adds the columns of a run that stays on.
@Suite struct Migration0020Tests {
    @Test func oldRowsReadAsNotKeptAndTheListHoldsOnlyKeptRuns() async throws {
        #expect(Migration0020.version == 20 && Migrations.all[19].version == 20)
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(19)))
        let old = try #require(RunID(rawValue: "run_01JD0000000000000000000001"))
        try await first.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, createdAt)
                    VALUES ('p', '/p', 'p', 1);
                    INSERT INTO runs (id, projectId, agentId, state, cwd, argv, profile,
                        filesystemMode, guestUser, guestPrivileged, networkMode, changeStatus,
                        snapshotTaken, gapCount, pinned)
                    VALUES ('\(old.rawValue)', 'p', 'claude-code', 'running', '/p', '[]', 'x',
                        'isolated', 'agent', 0, 'open', 'none', 0, 0, 0);
                    """)
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        let before = try #require(try await second.read { try $0.run(id: old) })
        #expect(!before.keepRunning && before.restartRule == nil && before.restartCount == 0)
        #expect(before.restartWindowStart == nil && !before.vmDiskKept)
        #expect(try await second.read { try $0.keptRuns() }.isEmpty)

        try await second.write { try $0.setRunKeepRunning(id: old, on: true, rule: .always) }
        try await second.write { try $0.setRunKeepRunning(id: old, on: true, rule: nil) }
        let kept = try await second.read { try $0.keptRuns() }
        #expect(kept.map(\.id) == [old] && kept.first?.restartRule == "always")
        try await second.write { try $0.setRunKeepRunning(id: old, on: false, rule: nil) }
        #expect(try await second.read { try $0.keptRuns() }.isEmpty)

        try await second.write { try $0.updateRunState(id: old, to: .completed) }
        await #expect(throws: (any Error).self) {
            try await second.write { try $0.setRunKeepRunning(id: old, on: true, rule: nil) }
        }
        try await second.close()
    }

    /// The mark is on one run at a time. A move after the person took it off changes
    /// nothing.
    @Test func theMarkMovesOnceAndNotAfterItWasTakenOff() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let ids = try (1...3).map {
            try #require(RunID(rawValue: "run_01JD000000000000000000000\($0)"))
        }
        try await database.write { db in
            try db.execute(
                sql: "INSERT INTO projects (id, path, name, createdAt) VALUES ('p', '/p', 'p', 1)")
            for id in ids {
                try db.insertRun(
                    Run(
                        id: id, projectId: "p", agentId: "claude-code", state: .running,
                        cwd: "/p", argv: [], profile: "x", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .open))
            }
            try db.setRunKeepRunning(id: ids[0], on: true, rule: .afterRestart)
            try db.setRunRestarts(id: ids[0], count: 3, windowStart: 7)
            try db.setRunDiskKept(id: ids[0], true)
        }
        try await database.write { try $0.moveRunKept(from: ids[0], to: ids[1]) }
        let old = try #require(try await database.read { try $0.run(id: ids[0]) })
        let new = try #require(try await database.read { try $0.run(id: ids[1]) })
        #expect(!old.keepRunning && old.vmDiskKept)
        #expect(new.keepRunning && new.restartCount == 3 && new.restartWindowStart == 7)
        #expect(new.restartRule == RestartRule.afterRestart.rawValue && !new.vmDiskKept)

        await #expect(throws: AviaryError.self) {
            try await database.write { try $0.moveRunKept(from: ids[0], to: ids[2]) }
        }
        // A new run that is not there: the old one keeps the mark.
        let gone = try #require(RunID(rawValue: "run_01JD0000000000000000000009"))
        await #expect(throws: AviaryError.self) {
            try await database.write { try $0.moveRunKept(from: ids[1], to: gone) }
        }
        #expect(try await database.read { try $0.keptRuns() }.map(\.id) == [ids[1]])
        try await database.write { try $0.clearRunKept(id: ids[1]) }
        try await database.write { try $0.clearRunKept(id: gone) }
        #expect(try await database.read { try $0.keptRuns() }.isEmpty)
        #expect(try await database.read { try $0.stoppedRunVMs(run: ids[0]) }.isEmpty)
    }
}
