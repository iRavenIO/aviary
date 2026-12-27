import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// A log failure is written as a `system` event of each live run, after the
/// reserve file is released, even when the disk reports no free space.
@Suite(.timeLimit(.minutes(1))) struct LogFailureEventTests {
    @Test func theFailureIsAnEventOfEachLiveRunAndNotOfAnEndedOne() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-log-failure-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let database = try AviaryDatabase(folder: folder)
        let live = RunID(generator: ULIDGenerator())
        let ended = RunID(generator: ULIDGenerator())
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            for (id, state) in [(live, RunState.running), (ended, .completed)] {
                try db.insertRun(
                    Run(
                        id: id, projectId: "p-abc123", agentId: "claude-code", state: state,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            }
        }
        let free = HealthLocked<UInt64>(1 << 40)
        let keptReserve = HealthLocked<Bool?>(nil)
        let health = LogHealth(
            folder: folder, ceiling: .milliseconds(250), reserveBytes: 1 << 20,
            freeSpace: { free.withLock { $0 } },
            pause: { _ in },
            unpause: {},
            writeFailureRecord: { reason in
                keptReserve.withLock {
                    $0 = FileManager.default.fileExists(atPath: folder.logReserve.path)
                }
                try await LogHealth.writeFailureEvents(reason, to: database, at: 7)
            },
            onChange: { _ in })
        await health.start()
        // The disk is full: the record must still be written, in the reserve's space.
        free.withLock { $0 = 0 }
        await health.writeFailed("the disk is full")
        #expect(keptReserve.withLock { $0 } == false)

        let liveEvents = try await database.read {
            try Event.fetchAll(
                $0, sql: "SELECT * FROM events WHERE runId = ?", arguments: [live.rawValue])
        }
        let event = try #require(liveEvents.first)
        #expect(liveEvents.count == 1)
        #expect(event.kind == .system)
        #expect(event.status == .error)
        #expect(event.summary.contains("the disk is full"))
        let endedCount = try await database.read {
            try Int.fetchOne(
                $0, sql: "SELECT COUNT(*) FROM events WHERE runId = ?",
                arguments: [ended.rawValue])
        }
        #expect(endedCount == 0)
        try await database.close()
    }
}
