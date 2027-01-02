import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryRuns

private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<3_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// `run.maxMinutes`, through the coordinator. The clock is the test's.
@Suite struct RunTimeLimitTests {
    private func start(
        _ time: StandbyTestClock, maxMinutes: Int?, life: RunLife,
        interaction: RunInteraction = .terminal, standby: StandbyTestClock? = nil,
        keepRunning: Bool = false
    ) async throws -> (World, RunID) {
        let w = World(
            limitClock: time, standbyClock: standby, promptArgs: ["--", "{prompt}"],
            headless: HeadlessRunTests.headless)
        var config = FrozenRunConfig(configHash: "h")
        config.maxMinutes = maxMinutes
        config.keepRunning = keepRunning
        config.restartRule = keepRunning ? RestartRule.always.rawValue : nil
        w.config.set(config)
        var request = w.request()
        request.life = life
        request.interaction = interaction
        if life == .task { request.prompt = RunPrompt("fix it") }
        request.detached = true
        return (w, try await w.coordinator.start(request).runId)
    }

    @Test func theLimitEndsATaskAsAStopDoes() async throws {
        let time = StandbyTestClock()
        let (w, id) = try await start(
            time, maxMinutes: 5, life: .task, interaction: .nobody)
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(5 * 60 - 1))
        #expect(await until { time.sleeperCount == 1 })
        #expect(w.log.count("records.interrupted") == 0)
        w.vms.firstChannels?.receiver.withLock { $0 }?.receive(
            .data(Array(#"{"result":"half"}"#.utf8)))
        time.advance(by: .seconds(1))
        #expect(await w.coordinator.end(of: id) == .interrupted(.timeLimit))
        let stored = try #require(w.records.results.withLock { $0 }.first)
        #expect(stored.result.endReason == .timeLimit)
        #expect(stored.result.lastMessage == "half")
        // The guest got its signal, as for a Stop.
        #expect(stored.result.signal == 15)
        let lines = w.log.all
        let said = try #require(lines.firstIndex(of: "records.timeLimit 5"))
        let ended = try #require(lines.firstIndex(of: "records.interrupted"))
        #expect(said < ended)
        #expect(time.sleeperCount == 0)
    }

    /// Negative: a step that fails after the limit does not hide what ended the run.
    @Test(arguments: [true, false])
    func aFailedStepKeepsTheLimitAsTheReason(vmStopFails: Bool) async throws {
        let time = StandbyTestClock()
        let (w, id) = try await start(time, maxMinutes: 5, life: .task, interaction: .nobody)
        let error = AviaryError(.internal, message: "no")
        if vmStopFails {
            w.vms.failStop.withLock { $0 = error }
        } else {
            w.workspaces.failFinish.withLock { $0 = error }
        }
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(5 * 60))
        guard case .failed = await w.coordinator.end(of: id) else {
            Issue.record("the failed step is not the run's state")
            return
        }
        #expect(w.records.results.withLock { $0 }.map(\.result.endReason) == [.timeLimit])
        let lines = w.log.all
        let said = try #require(lines.firstIndex(of: "records.timeLimit 5"))
        let ended = try #require(lines.firstIndex(of: "records.failed"))
        #expect(said < ended)
    }

    /// Low disk space pauses the VM, and the limit goes on counting, so a script always ends.
    @Test func aPausedTaskReachesItsLimitAndSaysThatItWasPaused() async throws {
        let time = StandbyTestClock()
        let (w, id) = try await start(time, maxMinutes: 5, life: .task, interaction: .nobody)
        let vm = try #require(w.records.run(id)?.vmId)
        await w.coordinator.vmPauseChanged(
            VMPauseSnapshot(generation: 1, reasons: [vm: [.disk, .sleep]]))
        #expect(w.records.run(id)?.state == .paused)
        #expect(await w.coordinator.pauseReason(id) == .lowDisk)
        await w.coordinator.vmPauseChanged(
            VMPauseSnapshot(generation: 2, reasons: [vm: [.sleep]]))
        #expect(await w.coordinator.pauseReason(id) == .macSleep)
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(5 * 60))
        #expect(await w.coordinator.end(of: id) == .interrupted(.timeLimit))
        let notes = await w.coordinator.notes(for: id)
        #expect(notes.contains { $0.contains("time limit of 5 minutes") })
        #expect(notes.contains("It was paused at that time: the Mac sleeps."))
        #expect(await w.coordinator.pauseReason(id) == nil)
    }

    /// Time the Mac sleeps does not count: the run's clock stands still, whatever the wall clock
    /// says, so the task wakes once, sees what is left and waits again.
    @Test func timeTheMacSleepsDoesNotCount() async throws {
        let time = StandbyTestClock()
        let ended = Mutex(0)
        let limit = RunTimeLimit(
            minutes: 5, clock: time, reached: { ended.withLock { $0 += 1 } })
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(4 * 60))
        // The Mac sleeps here for longer than what is left: the clock does not move.
        try await Task.sleep(for: .milliseconds(100))
        #expect(ended.withLock { $0 } == 0)
        time.advance(by: .seconds(59))
        try await Task.sleep(for: .milliseconds(50))
        #expect(ended.withLock { $0 } == 0)
        time.advance(by: .seconds(1))
        #expect(await until { ended.withLock { $0 } == 1 })
        limit.end()
        // The clock the daemon really uses is the one that stands still while the Mac sleeps.
        #expect(RunTimeLimit.macClock is SuspendingTelemetryClock)
    }

    /// The Desktop run has its own idle limit, so neither a file nor a policy value ends it.
    @Test func theDesktopRunHasNoTimeLimit() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites"])
        let time = StandbyTestClock()
        let w = DesktopRunTests.world(home, first: "Sites", limitClock: time, maxMinutes: 7)
        let id = try await w.coordinator.ensureDesktopRun()
        time.advance(by: .seconds(3600))
        #expect(time.sleeperCount == 0)
        #expect(w.records.run(id)?.state == .running)
        w.agentExits()
        #expect(await w.coordinator.end(of: id) == .completed(code: 0, signal: 0))
    }

    @Test func aRunThatEndsBeforeItsLimitIsNotTouched() async throws {
        let time = StandbyTestClock()
        let (w, id) = try await start(
            time, maxMinutes: 5, life: .task, interaction: .nobody)
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(5 * 60 - 1))
        #expect(await until { time.sleeperCount == 1 })
        w.agentExits()
        #expect(await w.coordinator.end(of: id) == .completed(code: 0, signal: 0))
        #expect(w.records.results.withLock { $0 }.first?.result.endReason == .exited)
        #expect(w.log.count("records.timeLimit 5") == 0)
        // Its clock went with it.
        #expect(await until { time.sleeperCount == 0 })
    }

    @Test func aTaskHas120MinutesAndASessionNoLimit() async throws {
        #expect(RunTimeLimit.minutes(nil, isTask: true) == 120)
        #expect(RunTimeLimit.minutes(nil, isTask: false) == nil)
        #expect(RunTimeLimit.minutes(1440, isTask: true) == 1440)
        #expect(RunTimeLimit.minutes(7, isTask: false) == 7)

        let time = StandbyTestClock()
        let (task, id) = try await start(time, maxMinutes: nil, life: .task)
        #expect(await until { time.sleeperCount == 1 })
        time.advance(by: .seconds(120 * 60 - 1))
        #expect(await until { time.sleeperCount == 1 })
        #expect(task.log.count("records.interrupted") == 0)
        time.advance(by: .seconds(1))
        #expect(await task.coordinator.end(of: id) == .interrupted(.timeLimit))

        let quiet = StandbyTestClock()
        let (session, other) = try await start(quiet, maxMinutes: nil, life: .session)
        #expect(quiet.sleeperCount == 0)
        session.agentExits()
        _ = await session.coordinator.end(of: other)
    }

    /// Time on standby counts, and the run is woken to be ended. A kept run stays ended.
    @Test func aSessionOnStandbyReachesItsLimitAndDoesNotComeBack() async throws {
        let time = StandbyTestClock()
        let idle = StandbyTestClock()
        let (w, id) = try await start(time, maxMinutes: 10, life: .session, standby: idle)
        #expect(await until { idle.sleeperCount == 1 && time.sleeperCount == 1 })
        idle.advance(by: .seconds(60))
        #expect(await until { await w.coordinator.isStandby(id) })
        time.advance(by: .seconds(600))
        #expect(await w.coordinator.end(of: id) == .interrupted(.timeLimit))

        let later = StandbyTestClock()
        let (kept, keptId) = try await start(
            later, maxMinutes: 1, life: .session, keepRunning: true)
        #expect(await until { later.sleeperCount == 1 })
        later.advance(by: .seconds(60))
        #expect(await kept.coordinator.end(of: keptId) == .interrupted(.timeLimit))
        #expect(kept.records.run(keptId)?.keepRunning == false)
    }

    /// Security negative test, through the real files: the policy's forced value beats the
    /// Project file, a range refuses a longer one, and a range holds when no file says anything.
    @Test func theFilesAndThePolicyGiveTheLimit() async throws {
        let cases: [(project: Int?, policy: String?, session: Int?, task: Int?)] = [
            (nil, nil, nil, nil), (15, nil, 15, 15),
            (600, "force:\n  run:\n    maxMinutes: 30\n", 30, 30),
            (600, "allow:\n  run.maxMinutes: {max: 60}\n", 60, 60),
            (nil, "allow:\n  run.maxMinutes: {max: 60}\n", 60, 60),
            (nil, "allow:\n  run.maxMinutes: {max: 600}\n", 600, 120),
            (nil, "allow:\n  run.maxMinutes: [10, 45, 20]\n", 45, 45),
            (nil, "allow:\n  run.maxMinutes: {min: 5}\n", nil, nil),
        ]
        for (project, policy, session, task) in cases {
            #expect(try await configured(project, policy, .session) == session, "\(policy ?? "")")
            #expect(try await configured(project, policy, .task) == task, "\(policy ?? "")")
        }
    }

    /// Security negative test, through `resolve`: under a limit a run gets no more processors,
    /// memory or network than it allows, and a task no other time.
    @Test func aRunGetsValuesInsideTheLimits() async throws {
        let policy =
            "allow:\n  run.vm.cpus: {max: 2}\n  run.vm.memory: [4GB]\n"
            + "  run.network.mode: [agent-mcp]\n  run.maxMinutes: {min: 180}\n"
        let task = try await resolved(nil, policy, .task)
        #expect(task.cpus == 2)
        #expect(task.memoryBytes == 4 << 30)
        #expect(task.networkMode == .agentMcp)
        #expect(task.network.mode?.rawValue == "agent-mcp")
        #expect(task.maxMinutes == 180)
        let more = "allow:\n  run.vm.cpus: [8]\n  run.vm.memory: [12GB, 16GB]\n"
        let session = try await resolved(nil, more, .session)
        #expect(session.cpus == 8)
        #expect(session.memoryBytes == 12 << 30)
    }

    /// Security negative test, the same way for `run.maxModelCalls`.
    @Test func theFilesAndThePolicyGiveTheLimitOfModelCalls() async throws {
        let cases: [(project: String, policy: String?, calls: Int?)] = [
            ("", nil, nil), ("run:\n  maxModelCalls: 9\n", nil, 9),
            ("run:\n  maxModelCalls: 9\n", "force:\n  run:\n    maxModelCalls: 5\n", 5),
            ("run:\n  maxModelCalls: 9\n", "allow:\n  run.maxModelCalls: {max: 6}\n", 6),
            ("run:\n  maxModelCalls: 4\n", "allow:\n  run.maxModelCalls: {max: 6}\n", 4),
            ("", "allow:\n  run.maxModelCalls: {max: 6}\n", 6),
            ("", "allow:\n  run.maxModelCalls: {min: 2}\n", nil),
        ]
        for (project, policy, calls) in cases {
            let made = try await resolved(nil, policy, .session, more: project)
            #expect(made.maxModelCalls == calls, "\(project) \(policy ?? "")")
        }
    }

    /// Security negative test: a limit that nobody could hold refuses the run.
    @Test func aLimitBesideAnUnreadModelHostIsRefused() async throws {
        let unread = "run:\n  network:\n    tlsPassthrough: [\"*.openai.com\"]\n"
        #expect(try await resolved(nil, nil, .session, more: unread).maxModelCalls == nil)
        await #expect(throws: AviaryError.self) {
            try await resolved(nil, nil, .session, more: unread + "  maxModelCalls: 9\n")
        }
        let other = "run:\n  maxModelCalls: 9\n  network:\n    tlsPassthrough: [a.example.com]\n"
        #expect(try await resolved(nil, nil, .session, more: other).maxModelCalls == 9)
    }

    private func configured(
        _ project: Int?, _ policy: String?, _ life: RunLife
    ) async throws -> Int? {
        try await resolved(project, policy, life).maxMinutes
    }

    private func resolved(
        _ project: Int?, _ policy: String?, _ life: RunLife, more: String = ""
    ) async throws -> FrozenRunConfig {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-limit-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".aviary", isDirectory: true)
        let entry = root.appendingPathComponent("projects/work-a1b2c3", isDirectory: true)
        let work = home.appendingPathComponent("work", isDirectory: true)
        for folder in [entry, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "schema: 1\nkind: Global\n".write(
            to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true, encoding: .utf8)
        let limit = project.map { "run:\n  maxMinutes: \($0)\n" } ?? ""
        try
            ("schema: 1\nkind: Project\nproject:\n  id: work-a1b2c3\n  name: work\n  path: "
            + work.path + "\n" + limit + more).write(
                to: entry.appendingPathComponent(ConfigRoot.fileName), atomically: true,
                encoding: .utf8)
        if let policy {
            let file = root.appendingPathComponent(ConfigRoot.policyFileName)
            try ("schema: 1\nkind: Policy\nid: acme\nversion: 7\n" + policy).write(
                to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        #expect((loader.load().policyInForce != nil) == (policy != nil))
        let resolver = LiveRunConfigResolver(
            snapshot: { loader.load() }, resolver: RunConfigResolver(physicalMemory: 16 << 30),
            memoryLimit: 16 << 30)
        var request = StartRunRequest(
            agentId: "claude-code", projectRoot: work.path, workingFolder: work.path,
            environment: [:], arguments: [])
        request.life = life
        return try await resolver.resolve(request, projectFolder: work.path)
    }

    @Test func aStopBeforeTheLimitIsAStop() async throws {
        let time = StandbyTestClock()
        let (w, id) = try await start(
            time, maxMinutes: 5, life: .task, interaction: .nobody)
        try await w.coordinator.stop(id)
        #expect(w.records.results.withLock { $0 }.first?.result.endReason == .stopped)
        #expect(await until { time.sleeperCount == 0 })
    }

    /// The lifecycle row says it, and `runResult` of a session, which stores no result, too.
    @Test func theDatabaseSaysWhyTheRunEnded() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-time-limit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let limited = RunID(generator: ULIDGenerator())
        let stopped = RunID(generator: ULIDGenerator())
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                    """)
            for run in [limited, stopped] {
                try db.insertRun(
                    Run(
                        id: run, projectId: "p-abc123", agentId: "claude-code", state: .starting,
                        cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                        guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
            }
        }
        let records = StoredRunRecords(database: database, now: { 7 })
        for run in [limited, stopped] {
            try await records.move(run, to: .running, startedAt: 1, endedAt: nil)
            if run == limited { await records.recordTimeLimit(run, minutes: 60) }
            try await records.move(run, to: .interrupted, startedAt: nil, endedAt: 9)
        }
        for (run, reason) in [(limited, RunEndReason.timeLimit), (stopped, .interrupted)] {
            let row = try #require(try await database.read { try $0.run(id: run) })
            #expect(try HeadlessResult.reply(for: row).result.endReason == reason)
            let events = try await database.read {
                try Event.fetchAll(
                    $0, sql: "SELECT * FROM events WHERE runId = ? ORDER BY id",
                    arguments: [run.rawValue])
            }
            let last = try #require(events.last)
            #expect(last.kind == .lifecycle)
            guard case .object(let attrs)? = last.attrs else {
                Issue.record("the row has no attributes")
                continue
            }
            #expect(attrs["reason"] == (run == limited ? .string("time-limit") : nil))
            #expect(
                last.summary
                    == (run == limited
                        ? "Run interrupted: it reached its time limit of 60 minutes"
                        : "Run interrupted"))
        }
        try await database.close()
    }
}
