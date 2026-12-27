import AviaryConfig
import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryRuns

// Local log: the project switch `failClosed` and the person's Resume of a
// run whose VMs were paused for a failed log. Databases live in temporary folders.

@Suite struct RunLogSwitchTests {
    private func config(failClosed: Bool) -> FrozenRunConfig {
        var frozen = FrozenRunConfig(configHash: "hash-1")
        frozen.failClosed = failClosed
        return frozen
    }

    @Test func theSwitchDefaultsToClosed() {
        #expect(FrozenRunConfig(configHash: "h").failClosed)
    }

    @Test func aRunWithTheSwitchOffTellsTheSinkItsVMFailsOpen() async throws {
        let opened = Mutex<[VMID]>([])
        let w = World(logFailOpen: { vm in opened.withLock { $0.append(vm) } })
        w.config.set(config(failClosed: false))
        let started = try await w.startRunning()
        let vm = try #require(w.onlyRunVM(started.runId))
        #expect(opened.withLock { $0 } == [vm])
        // The VM is exempt from the log pause from its start, not from a later call.
        #expect(w.vms.failOpenStarts.withLock { $0 } == [true])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func aRunWithTheSwitchOnLeavesTheSinkAlone() async throws {
        let opened = Mutex<[VMID]>([])
        let w = World(logFailOpen: { vm in opened.withLock { $0.append(vm) } })
        w.config.set(config(failClosed: true))
        let started = try await w.startRunning()
        #expect(opened.withLock { $0 }.isEmpty)
        #expect(w.vms.failOpenStarts.withLock { $0 } == [false])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func aResumeWhoseTestCommitPassesAttachesToTheLiveRun() async throws {
        let asked = Mutex(0)
        let w = World(logResume: {
            asked.withLock { $0 += 1 }
            return nil
        })
        let started = try await w.startRunning()
        let answer = try await w.coordinator.start(
            RunResumeTests.resuming(w, started.runId.rawValue))
        #expect(answer.liveRun)
        #expect(answer.runId == started.runId)
        #expect(asked.withLock { $0 } == 1)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func aResumeWhoseTestCommitFailsRefusesAndSaysWhy() async throws {
        let w = World(logResume: { "the disk is still nearly full" })
        let started = try await w.startRunning()
        do {
            _ = try await w.coordinator.start(
                RunResumeTests.resuming(w, started.runId.rawValue))
            Issue.record("the resume was accepted")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("the disk is still nearly full"))
            #expect(error.message.contains("stays paused"))
        }
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }
}

extension RunLogSwitchTests {
    /// A fail-open run is attached to although the log still fails.
    @Test func aFailOpenRunIsAttachedToWhileTheLogStillFails() async throws {
        let asked = Mutex(0)
        let w = World(logResume: {
            asked.withLock { $0 += 1 }
            return "the disk is still nearly full"
        })
        var frozen = FrozenRunConfig(configHash: "hash-1")
        frozen.failClosed = false
        w.config.set(frozen)
        let started = try await w.startRunning()
        let answer = try await w.coordinator.start(
            RunResumeTests.resuming(w, started.runId.rawValue))
        #expect(answer.liveRun)
        #expect(asked.withLock { $0 } == 1)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// Waking a run from standby by an attach tries the log's Resume, and a log that
    /// still fails refuses the attach with the reason.
    @Test func aWakeFromStandbyTriesTheLogResumeAndSaysWhy() async throws {
        let asked = Mutex(0)
        let w = World(logResume: {
            asked.withLock { $0 += 1 }
            return "the disk is still nearly full"
        })
        let started = try await w.startRunning()
        try await w.coordinator.pause(started.runId)
        do {
            _ = try await w.coordinator.attach(started.runId)
            Issue.record("the attach was accepted")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("the disk is still nearly full"))
        }
        #expect(asked.withLock { $0 } == 1)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func aWakeWithAHealthyLogAttaches() async throws {
        let w = World(logResume: { nil })
        let started = try await w.startRunning()
        try await w.coordinator.pause(started.runId)
        _ = try await w.coordinator.attach(started.runId)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }
}

/// The lifecycle event of a run's start carries `failClosed: false` when the project
/// fails open, and only then, and only at the start.
@Suite struct RunLogSwitchEventTests {
    private func firstEvents(
        failClosed: Bool?, resumed: Bool = false, failing: Bool = false
    ) async throws -> [Event] {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-log-switch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let records = StoredRunRecords(database: database, now: { 1 })
        let id = RunID(generator: ULIDGenerator())
        let row = Run(
            id: id, projectId: "p-abc123", agentId: "claude-code", state: .queued,
            cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        let stored = row
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            try db.insertRun(stored)
        }
        try await records.move(id, to: .starting, startedAt: nil, endedAt: nil)
        if failClosed == false { try await records.setFailOpen(id) }
        if failing {
            try await records.move(id, to: .failed, startedAt: nil, endedAt: 20)
        } else {
            try await records.move(id, to: .running, startedAt: 10, endedAt: nil)
        }
        if resumed {
            try await records.move(id, to: .paused, startedAt: nil, endedAt: nil)
            try await records.move(id, to: .running, startedAt: nil, endedAt: nil)
        }
        let events = try await database.read {
            try Event.fetchAll(
                $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                arguments: [id.rawValue])
        }
        try await database.close()
        return events
    }

    @Test func theFirstEventOfAFailOpenRunSaysSo() async throws {
        let events = try await firstEvents(failClosed: false)
        let first = try #require(events.first)
        #expect(first.summary == "Run started")
        guard case .object(let attrs)? = first.attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(attrs["failClosed"] == .bool(false))
        #expect(attrs["state"] == .string("running"))
    }

    @Test func aRunWithTheSwitchOnOrUnsetCarriesNoSuchAttribute() async throws {
        for setting in [true, nil] as [Bool?] {
            let events = try await firstEvents(failClosed: setting)
            guard case .object(let attrs)? = events.first?.attrs else {
                Issue.record("no attrs")
                return
            }
            #expect(attrs["failClosed"] == nil)
        }
    }

    /// The first lifecycle event of the run carries it, also when the run fails
    /// before it ever runs.
    @Test func aRunThatFailsBeforeRunningCarriesItOnItsFirstEvent() async throws {
        let events = try await firstEvents(failClosed: false, failing: true)
        let first = try #require(events.first)
        #expect(first.summary.hasPrefix("Run failed"))
        guard case .object(let attrs)? = first.attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(attrs["failClosed"] == .bool(false))
    }

    @Test func aResumeAfterAPauseDoesNotRepeatIt() async throws {
        let events = try await firstEvents(failClosed: false, resumed: true)
        let last = try #require(events.last)
        #expect(last.summary == "Run resumed")
        guard case .object(let attrs)? = last.attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(attrs["failClosed"] == nil)
    }
}

/// End to end: the project file's `failClosed` reaches the frozen configuration.
@Suite struct RunLogSwitchConfigTests {
    private func frozen(projectLine: String) async throws -> FrozenRunConfig {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-switch-home-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(ConfigRoot.folderName, isDirectory: true)
        let project = root.appendingPathComponent("projects/work-a1b2c3", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let work = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let folder = work.resolvingSymlinksInPath().path
        try "schema: 1\nkind: Global\n".write(
            to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true,
            encoding: .utf8)
        try
            ("schema: 1\nkind: Project\nproject:\n  id: work-a1b2c3\n  name: work\n  path: \(folder)\n"
            + projectLine)
            .write(
                to: project.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let snapshot = loader.load()
        try #require(snapshot.isValid, "\(snapshot.renderedDiagnostics())")
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(physicalMemory: 16 << 30),
            memoryLimit: 16 << 30)
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: folder, workingFolder: folder,
            environment: [:], arguments: [])
        return try await resolver.resolve(request, projectFolder: folder)
    }

    @Test func theProjectFileSwitchesItOff() async throws {
        #expect(try await frozen(projectLine: "failClosed: false\n").failClosed == false)
    }

    @Test func withoutTheKeyOrWithItOnTheLogFailsClosed() async throws {
        #expect(try await frozen(projectLine: "").failClosed)
        #expect(try await frozen(projectLine: "failClosed: true\n").failClosed)
    }
}
