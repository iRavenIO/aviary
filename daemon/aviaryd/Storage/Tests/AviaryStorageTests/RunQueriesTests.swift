import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

@Suite struct RunQueriesTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase

        init() throws {
            home = try makeTemporaryHome()
            database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }
    }

    private func run(_ state: RunState = .queued) -> Run {
        Run(
            id: RunID(generator: ULIDGenerator()), projectId: "p-abc123", agentId: "claude-code",
            state: state, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
    }

    private func project(_ id: String = "p-abc123", path: String = "/work/p") -> Project {
        Project(id: id, path: path, name: "p", configValid: true, createdAt: 5)
    }

    @Test func runRoundTripsEveryColumn() async throws {
        let fixture = try Fixture()
        var full = run(.completed)
        full.agentVersion = "2.1.0"
        full.vmId = "vm-007"
        full.exitCode = 3
        full.startedAt = 10
        full.endedAt = 20
        full.argv = ["--print", "hi"]
        full.imageId = .golden(ImageID(generator: ULIDGenerator()))
        full.imageVersion = 4
        full.imageDigest = "sha256:abc"
        full.guestUid = 1000
        full.guestPrivileged = true
        full.networkMode = .open
        full.changeStatus = .pending
        full.snapshotTaken = true
        full.effectiveConfig = .object(["a": .int(1)])
        full.configOrigins = .object(["a": .string("project")])
        full.configHash = "h"
        full.coverage = .object(["x": .int(2)])
        full.gapCount = 2
        full.chainHead = "ff"
        full.stats = .object(["n": .int(9)])
        full.resumeOf = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"
        full.agentSessionId = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
        let stored = full
        try await fixture.database.write { db in try db.insertRun(stored) }
        let read = try await fixture.database.read { try $0.run(id: stored.id) }
        #expect(read == full)
        await fixture.remove()
    }

    @Test func theAgentSessionIdIsStoredOnlyWhenItIsACanonicalUUID() async throws {
        let fixture = try Fixture()
        let start = run(.completed)
        try await fixture.database.write { db in try db.insertRun(start) }
        let good = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
        for bad in ["../x", good.uppercased(), good + "0", "a; b", ""] {
            await #expect(throws: AviaryError.self, "id \(bad)") {
                try await fixture.database.write {
                    try $0.setRunAgentSession(id: start.id, sessionId: bad)
                }
            }
        }
        var read = try await fixture.database.read { try $0.run(id: start.id) }
        #expect(read?.agentSessionId == nil)
        try await fixture.database.write {
            try $0.setRunAgentSession(id: start.id, sessionId: good)
        }
        read = try await fixture.database.read { try $0.run(id: start.id) }
        #expect(read?.agentSessionId == good)
        await #expect(throws: AviaryError.self) {
            try await fixture.database.write {
                try $0.setRunAgentSession(
                    id: RunID(generator: ULIDGenerator()), sessionId: good)
            }
        }
        await fixture.remove()
    }

    /// Only a later run of the same project and agent counts as newer.
    @Test func aNewerRunIsOneOfTheSameProjectAndAgentMadeLater() async throws {
        let fixture = try Fixture()
        let ids = ULIDGenerator()
        func make(_ project: String, _ agent: String) -> Run {
            var row = run(.completed)
            row.id = RunID(generator: ids)
            row.projectId = project
            row.agentId = agent
            return row
        }
        let first = make("p-abc123", "claude-code")
        let otherProject = make("p-other1", "claude-code")
        let otherAgent = make("p-abc123", "other")
        try await fixture.database.write { db in
            for row in [first, otherProject, otherAgent] { try db.insertRun(row) }
        }
        #expect(try await fixture.database.read { try $0.hasNewerRun(than: first) } == false)
        let later = make("p-abc123", "claude-code")
        try await fixture.database.write { db in try db.insertRun(later) }
        #expect(try await fixture.database.read { try $0.hasNewerRun(than: first) })
        #expect(try await fixture.database.read { try $0.hasNewerRun(than: later) } == false)
        await fixture.remove()
    }

    @Test func everyAllowedTransitionIsApplied() async throws {
        let fixture = try Fixture()
        let moves: [(RunState, RunState)] = [
            (.queued, .starting), (.starting, .running), (.running, .completed),
            (.queued, .failed), (.starting, .failed), (.running, .failed),
            (.queued, .interrupted), (.starting, .interrupted), (.running, .interrupted),
        ]
        for (from, to) in moves {
            let start = run(from)
            try await fixture.database.write { db in
                try db.insertRun(start)
                try db.updateRunState(id: start.id, to: to, endedAt: 99)
            }
            let read = try await fixture.database.read { try $0.run(id: start.id) }
            #expect(read?.state == to, "\(from) to \(to)")
            #expect(read?.endedAt == 99)
        }
        await fixture.remove()
    }

    @Test func everyRefusedTransitionThrowsAndKeepsTheRow() async throws {
        let fixture = try Fixture()
        for from in RunState.allCases {
            for to in RunState.allCases where !from.canMove(to: to) {
                let start = run(from)
                try await fixture.database.write { try $0.insertRun(start) }
                await #expect(throws: AviaryError.self) {
                    try await fixture.database.write {
                        try $0.updateRunState(id: start.id, to: to, endedAt: 1)
                    }
                }
                let read = try await fixture.database.read { try $0.run(id: start.id) }
                #expect(read == start, "\(from) to \(to)")
            }
        }
        await fixture.remove()
    }

    @Test func stateUpdateKeepsTimesItWasNotGivenAndMissingRunIsNotFound() async throws {
        let fixture = try Fixture()
        var start = run(.queued)
        start.startedAt = 7
        let stored = start
        try await fixture.database.write { db in
            try db.insertRun(stored)
            try db.updateRunState(id: stored.id, to: .starting)
        }
        let read = try await fixture.database.read { try $0.run(id: stored.id) }
        #expect(read?.startedAt == 7)
        #expect(read?.endedAt == nil)
        let missing = RunID(generator: ULIDGenerator())
        await #expect(throws: AviaryError.self) {
            try await fixture.database.write { try $0.setRunVM(id: missing, vmId: "vm-001") }
        }
        await fixture.remove()
    }

    @Test func settersChangeOnlyTheirColumns() async throws {
        let fixture = try Fixture()
        let start = run(.running)
        let image = AnyImageID.golden(ImageID(generator: ULIDGenerator()))
        try await fixture.database.write { db in
            try db.insertRun(start)
            try db.setRunVM(id: start.id, vmId: "vm-004")
            try db.setRunExit(id: start.id, exitCode: 137, endedAt: 55)
            try db.setRunImage(id: start.id, imageId: image, version: 2, digest: "sha256:d")
        }
        let read = try await fixture.database.read { try $0.run(id: start.id) }
        var expected = start
        expected.vmId = "vm-004"
        expected.exitCode = 137
        expected.endedAt = 55
        expected.imageId = image
        expected.imageVersion = 2
        expected.imageDigest = "sha256:d"
        #expect(read == expected)
        await fixture.remove()
    }

    @Test func recoveryQueryFindsOnlyUnfinishedRunsIncludingPaused() async throws {
        let fixture = try Fixture()
        let runs = [
            run(.queued), run(.starting), run(.running), run(.paused), run(.completed),
            run(.failed), run(.interrupted),
        ]
        try await fixture.database.write { db in for item in runs { try db.insertRun(item) } }
        let left = try await fixture.database.read { try $0.runsLeftActive() }
        #expect(Set(left.map(\.state)) == [.queued, .starting, .running, .paused])
        #expect(left.count == 4)
        let active = try await fixture.database.read { try $0.activeRuns() }
        #expect(active.map(\.id) == left.map(\.id))
        await fixture.remove()
    }

    @Test func listsByPageNewestFirst() async throws {
        let fixture = try Fixture()
        let runs = (0..<5).map { _ in run(.completed) }.sorted { $0.id < $1.id }
        try await fixture.database.write { db in for item in runs { try db.insertRun(item) } }
        for (offset, want) in [(0, [4, 3]), (2, [2, 1]), (4, [0]), (5, [])] {
            let page = try await fixture.database.read {
                try $0.runs(RunListRequest(limit: 2, offset: offset))
            }
            #expect(page.map(\.id) == want.map { runs[$0].id })
        }
        await fixture.remove()
    }

    @Test func aListIsFilteredBeforeItIsCutIntoPages() async throws {
        let fixture = try Fixture()
        let states: [RunState] = [.running, .completed, .failed, .completed, .completed]
        var runs = states.map { run($0) }.sorted { $0.id < $1.id }
        for (index, state) in states.enumerated() { runs[index].state = state }
        runs[1].keepRunning = true
        runs[2].keepRunning = true
        runs[4].projectId = "p-other"
        let stored = runs
        try await fixture.database.write { db in for item in stored { try db.insertRun(item) } }
        func list(_ filter: RunListRequest) async throws -> [Int] {
            try await fixture.database.read { try $0.runs(filter) }.map { run in
                stored.firstIndex { $0.id == run.id } ?? -1
            }
        }
        #expect(try await list(RunListRequest(states: [.completed], limit: 2)) == [4, 3])
        #expect(try await list(RunListRequest(states: [.completed], limit: 2, offset: 2)) == [1])
        #expect(try await list(RunListRequest(states: [.running, .failed])) == [2, 0])
        #expect(try await list(RunListRequest(states: [])) == [])
        #expect(try await list(RunListRequest(projectId: "p-other")) == [4])
        #expect(try await list(RunListRequest(keepRunning: true)) == [2, 1])
        #expect(try await list(RunListRequest(keepRunning: false)) == [4, 3, 0])
        #expect(try await list(RunListRequest(states: [.completed], keepRunning: true)) == [1])
        await fixture.remove()
    }

    /// T.14: a list neither reads nor decodes where each key of the configuration came from, and
    /// keeps of the configuration only what it shows. Everything else is the row's.
    @Test func aListLeavesTheConfigurationOut() async throws {
        let fixture = try Fixture()
        for (index, agent) in [
            ["skipPermissions": RecordJSON.bool(true), "model": .string("x")],
            ["skipPermissions": .bool(false)], ["model": .string("x")],
        ].enumerated() {
            var full = run(.completed)
            full.effectiveConfig = .object([
                "run": .object(["agent": .object(agent)]), "vm": .object(["cpus": .int(4)]),
            ])
            full.configOrigins = .object(["run.agent.model": .string("project")])
            full.coverage = .object(["x": .int(2)])
            full.title = "a title"
            full.resumeOf = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"
            let stored = full
            try await fixture.database.write { try $0.insertRun(stored) }
            let listed = try #require(
                try await fixture.database.read { try $0.runs(RunListRequest(limit: 1)) }.first)
            full.configOrigins = nil
            full.coverage = nil
            full.effectiveConfig = .object([
                "run": .object([
                    "agent": .object([
                        "skipPermissions": [RecordJSON.bool(true), .bool(false), .null][index]
                    ])
                ])
            ])
            #expect(listed == full)
        }
        let bare = run(.completed)
        try await fixture.database.write { try $0.insertRun(bare) }
        #expect(try await fixture.database.read { try $0.runs(RunListRequest(limit: 1)) } == [bare])
        await fixture.remove()
    }

    /// T.14: a list asks for the resumes of every ended run, so that question may not read the
    /// whole table.
    @Test func theResumesOfARunAreFoundByAnIndex() async throws {
        let fixture = try Fixture()
        let plan = try await fixture.database.read { db in
            try Row.fetchAll(
                db,
                sql: "EXPLAIN QUERY PLAN SELECT * FROM runs WHERE resumeOf = ? ORDER BY id",
                arguments: ["run_1"]
            ).map { $0["detail"] as String }
        }
        #expect(plan.first?.contains("USING INDEX runs_resumeOf") == true, "\(plan)")
        await fixture.remove()
    }

    /// A task's last message can be 256 KiB: a list does not carry it, the run itself does.
    @Test func aListLeavesTheTaskResultOut() async throws {
        let fixture = try Fixture()
        let plain = run(.completed)
        let task = run(.completed)
        try await fixture.database.write { db in
            try db.insertRun(plain)
            try db.insertRun(task)
            try db.setRunStat(id: task.id, "start", .object(["task": .bool(true)]))
            try db.setRunStat(
                id: task.id, "taskResult", .object(["lastMessage": .string("long")]))
        }
        let whole = try await fixture.database.read { try $0.run(id: task.id) }
        let list = try await fixture.database.read { try $0.runs(RunListRequest()) }
        #expect(list.count == 2)
        let listed = try #require(list.first { $0.id == task.id })
        #expect(listed.stats == .object(["start": .object(["task": .bool(true)])]))
        var same = listed
        same.stats = whole?.stats
        #expect(same == whole)
        #expect(list.first { $0.id == plain.id }?.stats == plain.stats)
        guard case .object(let members)? = whole?.stats else {
            Issue.record("the run has no stats")
            return
        }
        #expect(members["taskResult"] != nil)
        await fixture.remove()
    }

    @Test func projectsInsertFindAndTouch() async throws {
        let fixture = try Fixture()
        let item = project()
        try await fixture.database.write { db in try db.insertProject(item) }
        let byId = try await fixture.database.read { try $0.project(id: "p-abc123") }
        let byPath = try await fixture.database.read { try $0.project(path: "/work/p") }
        #expect(byId == item)
        #expect(byPath == item)
        let none = try await fixture.database.read { try $0.project(path: "/other") }
        #expect(none == nil)
        try await fixture.database.write { try $0.touchProject(id: "p-abc123", lastRunAt: 42) }
        let touched = try await fixture.database.read { try $0.project(id: "p-abc123") }
        #expect(touched?.lastRunAt == 42)
        await #expect(throws: AviaryError.self) {
            try await fixture.database.write { try $0.touchProject(id: "nope", lastRunAt: 1) }
        }
        await fixture.remove()
    }

    @Test func runFoldersFollowSpec92() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let id = RunID(generator: ULIDGenerator())
        #expect(FileManager.default.fileExists(atPath: folder.runs.path))
        let expectedRun = folder.runs.appendingPathComponent(id.rawValue, isDirectory: true)
        #expect(folder.runFolder(id) == expectedRun)
        #expect(folder.baseline(id).path == folder.runFolder(id).path + "/baseline")
        #expect(folder.staging(id).path == folder.runFolder(id).path + "/staging")
        #expect(folder.workspace(id).path == folder.runFolder(id).path + "/workspace")
        let vm = folder.vms.path + "/vm-018"
        #expect(try folder.shareFolder("vm-018").path == vm + "/share")
        #expect(try folder.shareWorkspace("vm-018").path == vm + "/share/workspace")
        #expect(throws: AviaryError.self) { try folder.shareFolder("../x") }
    }
}
