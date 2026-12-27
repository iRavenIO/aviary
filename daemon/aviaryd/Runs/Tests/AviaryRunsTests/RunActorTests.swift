import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import GRDB
import Testing

@testable import AviaryRuns

/// Who the coordinator names for a start, an end, a pause and a resume: the table of
/// `docs/record-contract.md`, section 5.
@Suite(.timeLimit(.minutes(5))) struct RunActorTests {
    private func actors(_ w: World) -> [String] { w.records.actors.withLock { $0 } }

    private func until(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<6000 {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func aRunThatEndsByItselfNamesNobodyAtItsEnd() async throws {
        let w = World()
        let started = try await w.startRunning()
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(actors(w) == ["running person", "completed nobody"])
    }

    @Test func aStopNamesThePersonOrAviary() async throws {
        for (stop, name) in [(0, "person"), (1, "system"), (2, "system")] {
            let w = World()
            let id = try await w.startRunning().runId
            switch stop {
            case 0: try await w.coordinator.stop(id)
            case 1: try await w.coordinator.stopForShutdown(id)
            default: try await w.coordinator.stopForLostClient(id)
            }
            #expect(actors(w).last == "interrupted " + name, "stop \(stop)")
        }
    }

    @Test func theTimeLimitIsAviarys() async throws {
        let time = StandbyTestClock()
        let w = World(limitClock: time)
        var config = FrozenRunConfig(configHash: "h")
        config.maxMinutes = 5
        w.config.set(config)
        let id = try await w.startRunning().runId
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(5 * 60))
        #expect(await w.coordinator.end(of: id) == .interrupted(.timeLimit))
        #expect(actors(w).last == "interrupted system")
    }

    @Test func aPauseByHandAndTheAttachThatEndsItArePersons() async throws {
        let w = World(standbyClock: StandbyTestClock())
        let id = try await w.startRunning().runId
        try await w.coordinator.pause(id)
        _ = try await w.coordinator.attach(id)
        #expect(
            actors(w) == [
                "running person", "standby person", "paused person", "wake person",
                "running person",
            ])
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func aFullDiskIsAviarys() async throws {
        let w = World()
        let id = try await w.startRunning().runId
        let vm = try #require(w.records.run(id)?.vmId)
        await w.coordinator.vmPauseChanged(VMPauseSnapshot(generation: 1, reasons: [vm: [.disk]]))
        await w.coordinator.vmPauseChanged(VMPauseSnapshot(generation: 2, reasons: [:]))
        #expect(actors(w) == ["running person", "paused system", "running system"])
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func anIdlePauseIsAviarys() async throws {
        let time = StandbyTestClock()
        let w = World(standbyClock: time)
        let id = try await w.startRunning().runId
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(60))
        #expect(await until { await w.coordinator.isStandby(id) })
        #expect(await until { actors(w).count == 3 })
        #expect(actors(w).suffix(2) == ["standby system", "paused system"])
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// Aviary started the kept run again after a restart: nobody asked for it.
    @Test func aRunThatAviaryStartsAgainIsAviarys() async throws {
        let w = RunRestartTests.world()
        _ = try RunRestartTests.leave(w, try await RunRestartTests.template(w), vm: 901)
        w.records.actors.withLock { $0 = [] }
        try await RunRestartTests.boot(w)
        #expect(RunRestartTests.live(w).count == 1)
        #expect(actors(w).contains("running system"))
        #expect(!actors(w).contains("running person"))
        try await RunRestartTests.end(w)
    }

    /// A stop of the old run reaches the one that goes on from it, in the same name.
    @Test(arguments: ["system", "person"])
    func aStopReachesTheNextRunInTheSameName(name: String) async throws {
        let w = RunRestartTests.world()
        let old = try RunRestartTests.leave(w, try await RunRestartTests.template(w), vm: 901)
        try await RunRestartTests.boot(w)
        w.records.actors.withLock { $0 = [] }
        if name == "system" {
            try await w.coordinator.stopForLostClient(old.id)
        } else {
            try await w.coordinator.stop(old.id)
        }
        #expect(actors(w).last == "interrupted " + name)
        #expect(RunRestartTests.live(w).isEmpty)
    }

    /// The store writes the actor into the record, reads it back from the record and lets the
    /// check of the chain pass. A step of the agent in the browser names nobody.
    @Test func theActorIsInTheStoredRecord() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-run-actors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let run = RunID(generator: ULIDGenerator())
        let row = Run(
            id: run, projectId: "p-abc123", agentId: "claude-code", state: .starting,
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
        let records = StoredRunRecords(database: database, now: { 7 })
        try await records.move(run, to: .running, startedAt: 1, endedAt: nil, actor: .macUser)
        await records.recordBrowserStep(run, BrowserStep(actor: .person, method: "Page.reload"))
        await records.recordBrowserStep(run, BrowserStep(actor: .agent, method: "Page.reload"))
        await records.recordHostEvent(run, .standby(byHand: false), actor: .macSystem)
        try await records.moveToEnd(run, .completed, endedAt: 9, task: nil, actor: nil)
        let stored = try await database.read {
            try Event.fetchAll(
                $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                arguments: [run.rawValue])
        }
        #expect(stored.map(\.actor) == [.macUser, .macUser, nil, .macSystem, nil])
        #expect(try await database.read { try $0.verifyEventChain(runId: run) } == nil)
        try await database.close()
    }
}
