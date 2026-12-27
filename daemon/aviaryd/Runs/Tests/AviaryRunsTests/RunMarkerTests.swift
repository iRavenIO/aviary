import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import AviaryRuns

// The run markers and the run-head entry. The database is in a
// temporary home, never the real data folder.

@Suite struct RunMarkerTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let records: StoredRunRecords
        let run: RunID

        init(heartbeat: Duration = .seconds(3600)) async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "aviary-run-markers-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            records = StoredRunRecords(database: database, now: { 5 }, heartbeatInterval: heartbeat)
            run = RunID(generator: ULIDGenerator())
            let row = Run(
                id: run, projectId: "p-abc123", agentId: "claude-code", state: .queued,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        """)
                try db.insertRun(row)
            }
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func markers() async throws -> [String] {
            let run = run
            return try await database.read { db in
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT json_extract(attrs, '$.marker') FROM events
                        WHERE runId = ? AND json_extract(attrs, '$.marker') IS NOT NULL ORDER BY id
                        """, arguments: [run.rawValue])
            }
        }

        func notEnded(live: Set<String> = []) async throws -> [String] {
            try await database.read { try $0.runsNotEnded(live: live) }
        }

        func running() async throws {
            try await records.move(run, to: .starting, startedAt: nil, endedAt: nil)
            try await records.move(run, to: .running, startedAt: 10, endedAt: nil)
        }
    }

    @Test func startAndEndMarkersAndOneRunHead() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        #expect(try await f.markers() == ["start"])
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        #expect(try await f.markers() == ["start", "end"])
        // The keys are pending here, so the end also notes `seal-unavailable`.
        let entries = try await f.database.read { try InstallLog.entries(in: $0) }.filter {
            $0.kind == .runHead
        }
        #expect(entries.count == 1 && entries[0].kind == .runHead)
        #expect(entries[0].runId == f.run.rawValue)
        let body = String(decoding: entries[0].body, as: UTF8.self)
        #expect(body.contains(#""state":"completed""#) && body.contains(#""ended":true"#))
        #expect(try await f.database.read { try InstallLog.verify(in: $0) } == nil)
        #expect(try await f.notEnded().isEmpty)
    }

    @Test func theStartMarkerNamesTheClockAndTheRunIsChained() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        let run = f.run
        let clock = try await f.database.read {
            try String.fetchOne(
                $0,
                sql: """
                    SELECT json_extract(attrs, '$.clock') FROM events
                    WHERE runId = ? AND json_extract(attrs, '$.marker') = 'start'
                    """, arguments: [run.rawValue])
        }
        #expect(clock == "host-realtime")
        #expect(try await f.database.read { try $0.verifyEventChain(runId: run) } == nil)
        let chained = try await f.database.read {
            try Int.fetchOne(
                $0, sql: "SELECT COUNT(*) FROM events WHERE runId = ? AND canonical IS NOT NULL",
                arguments: [run.rawValue])
        }
        #expect(chained == 2)
    }

    /// Record contract, section 6.2: the start marker says how often a heartbeat comes. An
    /// interval outside 15 to 600 s, which only a test has, is not written.
    @Test(arguments: [(Duration.seconds(60), Int64(60)), (.seconds(600), 600), (.seconds(3600), 0)])
    func theStartMarkerNamesTheInterval(interval: Duration, written: Int64) async throws {
        let f = try await Fixture(heartbeat: interval)
        defer { Task { await f.remove() } }
        try await f.running()
        let run = f.run.rawValue
        let found = try await f.database.read {
            try Int64.fetchOne(
                $0,
                sql: """
                    SELECT json_extract(attrs, '$.heartbeatSeconds') FROM events
                    WHERE runId = ? AND json_extract(attrs, '$.marker') = 'start'
                    """, arguments: [run])
        }
        #expect(found ?? 0 == written)
    }

    @Test func aResumeIsNotAStartMarker() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .paused, startedAt: nil, endedAt: nil)
        try await f.records.move(f.run, to: .running, startedAt: nil, endedAt: nil)
        #expect(try await f.markers() == ["start"])
        // No run-head until the run ends.
        #expect(try await f.database.read { try InstallLog.entries(in: $0) }.isEmpty)
    }

    @Test func aRunKilledMidWayIsReportedNotEnded() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        // The daemon died: no end marker, and the run is not live any more.
        #expect(try await f.notEnded() == [f.run.rawValue])
        #expect(try await f.notEnded(live: [f.run.rawValue]).isEmpty)
        // The recovery writes no end marker, so the run stays "not ended"
        // after the next start too; it gets its `batch` loss in the same move.
        try await f.records.moveRecovered(f.run, endedAt: 30)
        #expect(try await f.notEnded() == [f.run.rawValue])
        #expect(try await f.markers().contains("end") == false)
        let run = f.run
        let losses = try await f.database.read {
            try String.fetchAll(
                $0,
                sql:
                    "SELECT json_extract(attrs, '$.what') FROM events WHERE runId = ? AND kind = 'loss'",
                arguments: [run.rawValue])
        }
        #expect(losses == ["batch"])
        #expect(try await f.database.read { try $0.run(id: run)?.state } == .interrupted)
        // A second recovery of the run is refused and adds no second loss.
        await #expect(throws: AviaryError.self) {
            try await f.records.moveRecovered(f.run, endedAt: 40)
        }
        #expect(
            try await f.database.read {
                try Int.fetchOne(
                    $0, sql: "SELECT COUNT(*) FROM events WHERE runId = ? AND kind = 'loss'",
                    arguments: [run.rawValue])
            } == 1)
    }

    /// Heartbeats go on while the run is paused (while it is live).
    @Test func heartbeatsGoOnWhilePaused() async throws {
        let f = try await Fixture(heartbeat: .milliseconds(20))
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .paused, startedAt: nil, endedAt: nil)
        let before = try await f.markers().filter { $0 == "heartbeat" }.count
        var beats = before
        for _ in 0..<200 where beats < before + 2 {
            try await Task.sleep(for: .milliseconds(25))
            beats = try await f.markers().filter { $0 == "heartbeat" }.count
        }
        #expect(beats >= before + 2)
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
    }

    @Test func aRunHeadIsWrittenOncePerRun() async throws {
        let f = try await Fixture()
        defer { Task { await f.remove() } }
        try await f.running()
        try await f.records.move(f.run, to: .failed, startedAt: nil, endedAt: 20)
        let run = f.run
        let again = try await f.database.write {
            try InstallLog.appendRunHead(
                runId: run.rawValue, state: "failed", startedAt: nil, endedAt: 20, in: $0)
        }
        #expect(again == nil)
        let heads = try await f.database.read { try InstallLog.entries(in: $0) }.filter {
            $0.kind == .runHead
        }
        #expect(heads.count == 1)
    }

    @Test func heartbeatsRunWhileRunningAndStopAtTheEnd() async throws {
        let f = try await Fixture(heartbeat: .milliseconds(20))
        defer { Task { await f.remove() } }
        try await f.running()
        var beats = 0
        for _ in 0..<200 where beats < 2 {
            try await Task.sleep(for: .milliseconds(25))
            beats = try await f.markers().filter { $0 == "heartbeat" }.count
        }
        #expect(beats >= 2)
        try await f.records.move(f.run, to: .completed, startedAt: nil, endedAt: 20)
        try await Task.sleep(for: .milliseconds(100))
        let after = try await f.markers()
        #expect(after.last == "end")
        #expect(after.filter { $0 == "end" }.count == 1)
    }
}
