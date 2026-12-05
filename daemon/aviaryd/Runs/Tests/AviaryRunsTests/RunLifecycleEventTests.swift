import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import AviaryRuns

// M5 ruling E5: the run's lifecycle events are written in the same transaction as the state
// change. The database is in a temporary home, never the real data folder.

@Suite struct RunLifecycleEventTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let records: StoredRunRecords
        let run: RunID

        init(
            clock: @escaping @Sendable () -> EpochMicroseconds = { 1 }, stats: RecordJSON? = nil
        ) async throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-run-events-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            records = StoredRunRecords(database: database, now: clock)
            run = RunID(generator: ULIDGenerator())
            let row = Run(
                id: run, projectId: "p-abc123", agentId: "claude-code", state: .queued,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual, stats: stats)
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

        func events() async throws -> [Event] {
            let run = run
            return try await database.read {
                try Event.fetchAll(
                    $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                    arguments: [run.rawValue])
            }
        }

        func move(_ state: RunState) async throws {
            try await records.move(run, to: state, startedAt: 10, endedAt: 20)
        }

        /// A move with no time of its own, as a pause or a resume.
        func moveWithoutTime(_ state: RunState) async throws {
            try await records.move(run, to: state, startedAt: nil, endedAt: nil)
        }
    }

    @Test func aRunThatCompletesWritesStartedAndCompleted() async throws {
        let f = try await Fixture()
        try await f.move(.starting)
        try await f.move(.running)
        try await f.records.setExit(f.run, code: 3, endedAt: 20)
        try await f.move(.completed)
        let list = try await f.events()
        #expect(list.map(\.summary) == ["Run started", "Run completed (exit 3)"])
        #expect(list.map(\.id) == [1, 2])
        #expect(list.allSatisfy { $0.kind == .lifecycle && $0.source == .hostVM })
        #expect(list.allSatisfy { $0.trust == .host && $0.status == .ok })
        await f.remove()
    }

    /// Review A-6: the time of a pause or a resume comes from the injected clock.
    @Test func aMoveWithoutATimeUsesTheInjectedClock() async throws {
        let f = try await Fixture(clock: { 777_000 })
        try await f.move(.starting)
        try await f.move(.running)
        try await f.moveWithoutTime(.paused)
        try await f.moveWithoutTime(.running)
        let list = try await f.events()
        #expect(list.map(\.summary) == ["Run started", "Run paused", "Run resumed"])
        #expect(list[1].ts == 777_000 && list[2].ts == 777_000 && list[0].ts == 20)
        await f.remove()
    }

    @Test func pauseResumeInterruptAndFailureHaveTheirWords() async throws {
        let f = try await Fixture()
        try await f.move(.starting)
        try await f.move(.running)
        try await f.move(.paused)
        try await f.move(.running)
        try await f.records.setFailure(f.run, reason: "The VM stopped")
        try await f.move(.failed)
        #expect(
            try await f.events().map(\.summary)
                == ["Run started", "Run paused", "Run resumed", "Run failed: The VM stopped"])
        #expect(try await f.events().last?.status == .error)

        let g = try await Fixture()
        try await g.move(.starting)
        try await g.move(.interrupted)
        #expect(try await g.events().map(\.summary) == ["Run interrupted"])
        await f.remove()
        await g.remove()
    }

    /// Security negative test: a move the state machine refuses leaves no event, and a
    /// failure reason of any length or content gives a bounded summary and a row that reads back.
    @Test func aRefusedMoveWritesNoEventAndAHostileReasonIsBounded() async throws {
        let f = try await Fixture()
        await #expect(throws: AviaryError.self) { try await f.move(.completed) }
        #expect(try await f.events().isEmpty)
        try await f.move(.starting)
        try await f.move(.running)
        let reason = "\u{202E}\"; DROP TABLE events; -- *" + String(repeating: "r", count: 5000)
        try await f.records.setFailure(f.run, reason: reason)
        try await f.move(.failed)
        // A move out of an end state is refused and adds nothing.
        await #expect(throws: AviaryError.self) { try await f.move(.running) }
        let list = try await f.events()
        #expect(list.map(\.id) == [1, 2])
        #expect(list[1].summary.unicodeScalars.count == Event.maxSummaryScalars)
        #expect(list[1].summary.hasPrefix("Run failed: \u{202E}\""))
        await f.remove()
    }

    /// Security negative test: the state machine and another writer append to one run at the
    /// same time; every id is used once.
    @Test func lifecycleAndOtherWritersShareOneIdSequence() async throws {
        let f = try await Fixture()
        let database = f.database
        let run = f.run
        async let other: Void = {
            for n in 0..<50 {
                try await database.write { db in
                    try db.appendEvent(
                        Event(
                            runId: run, id: 0, ts: Int64(n), kind: .net, source: .hostGateway,
                            trust: .host, summary: "GET a/b", status: .ok))
                }
            }
        }()
        try await f.move(.starting)
        try await f.move(.running)
        try await f.move(.paused)
        try await f.move(.running)
        try await f.move(.interrupted)
        try await other
        #expect(try await f.events().map(\.id) == Array(1...54))
        await f.remove()
    }

    /// Amendment C45: the `Run started` event carries the context size and the compaction mark
    /// from `runs.stats.context`; a resume does not repeat them.
    @Test func theStartedEventCarriesTheContextSizeAndTheMark() async throws {
        let stats: RecordJSON = .object([
            "context": .object(["size": .string("auto"), "compactAt": .int(400_000)])
        ])
        let f = try await Fixture(stats: stats)
        try await f.move(.starting)
        try await f.move(.running)
        try await f.moveWithoutTime(.paused)
        try await f.moveWithoutTime(.running)
        let list = try await f.events()
        #expect(list.map(\.summary) == ["Run started", "Run paused", "Run resumed"])
        guard case .object(let attrs)? = list.first?.attrs else {
            Issue.record("no attrs")
            await f.remove()
            return
        }
        #expect(attrs["contextSize"] == .string("auto"))
        #expect(attrs["compactAt"] == .int(400_000))
        #expect(attrs["state"] == .string("running"))
        if case .object(let resumed)? = list.last?.attrs {
            #expect(resumed["contextSize"] == nil)
        }
        await f.remove()
    }
}
