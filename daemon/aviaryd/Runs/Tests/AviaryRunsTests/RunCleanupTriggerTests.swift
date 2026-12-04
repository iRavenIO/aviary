import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A fake clean-up: it records the call and the run's state at that moment.
final class FakeCleanup: RunCleaning {
    private let calls = Mutex<[RunState?]>([])
    private let state = Mutex<(@Sendable (RunID) -> RunState?)?>(nil)
    private let callLog = Mutex<CallLog?>(nil)
    private let held = Mutex(false)
    private let cancelled = Mutex(false)

    /// Holds every call until its task is cancelled.
    func hold() { held.withLock { $0 = true } }

    /// True when a held call saw its task cancelled.
    var sawCancel: Bool { cancelled.withLock { $0 } }

    func attach(_ log: CallLog, state read: @escaping @Sendable (RunID) -> RunState?) {
        callLog.withLock { $0 = log }
        state.withLock { $0 = read }
    }

    var all: [RunState?] { calls.withLock { $0 } }

    /// The runs `runEndedWithoutWork` was called for, with their state then.
    private let withoutWork = Mutex<[RunState?]>([])
    var allWithoutWork: [RunState?] { withoutWork.withLock { $0 } }

    func runEndedWithoutWork(run: RunID) async -> [String] {
        let seen = state.withLock { $0 }?(run)
        withoutWork.withLock { $0.append(seen) }
        return ["retention note"]
    }

    func runEnded(run: RunID) async -> [String] {
        let seen = state.withLock { $0 }?(run)
        calls.withLock { $0.append(seen) }
        callLog.withLock { $0 }?.add("cleanup.runEnded")
        while held.withLock({ $0 }), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if Task.isCancelled { cancelled.withLock { $0 = true } }
        return ["cleanup note"]
    }
}

/// Ruling E92 at the coordinator, and the discard guard of the run folder (W6-DAEMON-11).
@Suite struct RunCleanupTriggerTests {
    /// The end of a run that kept its work calls the clean-up once, after its state moved.
    @Test func theEndOfARunCallsTheCleanupAfterTheStateMoved() async throws {
        let fake = FakeCleanup()
        let world = World(cleanup: fake)
        let records = world.records
        fake.attach(world.log) { id in records.runs.first { $0.id == id }?.state }
        let started = try await world.startRunning()
        world.agentExits()
        _ = await world.coordinator.end(of: started.runId)
        for _ in 0..<400 where fake.all.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.all.count == 1)
        #expect(fake.all.first == .completed)
        #expect(world.daemonLogLines.contains { $0.contains("cleanup note") })
    }

    /// Review M3, M2: the end of a run does not wait for its clean-up, which runs in a tracked
    /// task; `stopCleanups` cancels that task and returns once it has ended.
    @Test func theCleanupRunsInATrackedTaskThatAStopEnds() async throws {
        let fake = FakeCleanup()
        fake.hold()
        let world = World(cleanup: fake)
        let records = world.records
        fake.attach(world.log) { id in records.runs.first { $0.id == id }?.state }
        let started = try await world.startRunning()
        world.agentExits()
        _ = await world.coordinator.end(of: started.runId)
        for _ in 0..<400 where fake.all.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.all.count == 1)
        // The clean-up is still held, yet the coordinator is free and tracks it.
        #expect(await world.coordinator.cleanupsInFlight == 1)
        #expect(await world.coordinator.activeRuns.isEmpty)
        await world.coordinator.stopCleanups()
        #expect(fake.sawCancel)
        #expect(await world.coordinator.cleanupsInFlight == 0)
    }

    /// A run that never reached Running keeps no work, so nothing is cleaned.
    @Test func aRunThatFailedToStartIsNotCleaned() async throws {
        let fake = FakeCleanup()
        let world = World(cleanup: fake)
        world.vms.failStart.withLock {
            $0 = AviaryError(.internal, message: "The VM could not start.")
        }
        _ = try? await world.startRunning()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fake.all.isEmpty)
    }

    /// Review 1 of W11-DAEMON-1, H1: a run that kept no work still ends its hold on a base
    /// version, so the part of the clean-up that needs no work (base retention) runs for it,
    /// after its state moved to its end. The Changes clean-up does not.
    @Test func aRunWithNoWorkStillGetsBaseRetention() async throws {
        let fake = FakeCleanup()
        let world = World(cleanup: fake)
        let records = world.records
        fake.attach(world.log) { id in records.runs.first { $0.id == id }?.state }
        world.vms.failStart.withLock {
            $0 = AviaryError(.internal, message: "The VM could not start.")
        }
        _ = try? await world.startRunning()
        for _ in 0..<400 where fake.allWithoutWork.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.all.isEmpty)
        #expect(fake.allWithoutWork.count == 1)
        #expect(fake.allWithoutWork.first == .failed, "the run's hold had ended")
        #expect(world.daemonLogLines.contains { $0.contains("retention note") })
    }

    // MARK: discardRunFolder

    private static func place() throws -> (String, DataFolder) {
        let root = NSTemporaryDirectory() + "aviary-discard-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: root + "/home", withIntermediateDirectories: true)
        let data = try DataFolder.open(
            home: URL(fileURLWithPath: root + "/home", isDirectory: true),
            storageRoot: root + "/data")
        return (root, data)
    }

    private static func forbidden(_ root: String) -> ForbiddenFolders {
        ForbiddenFolders(
            homeFolder: root + "/home", configRoot: root + "/home/.aviary",
            dataFolder: root + "/data")
    }

    /// Security negative test: a run folder that holds a checkpoint is never deleted, even
    /// when its workspace is gone after a clean-up.
    @Test func aFolderWithACheckpointIsKept() async throws {
        let (root, data) = try Self.place()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let run = RunID(generator: ULIDGenerator())
        let checkpoint = data.runFolder(run).path + "/checkpoints/1"
        try FileManager.default.createDirectory(
            atPath: checkpoint, withIntermediateDirectories: true)
        let workspaces = LiveRunWorkspaces(data: data, forbidden: Self.forbidden(root))
        try await workspaces.discardRunFolder(run)
        #expect(FileManager.default.fileExists(atPath: checkpoint))
    }

    /// Security negative test: a cleaned run's folder is kept even with no checkpoint left.
    @Test func aCleanedFolderIsKept() async throws {
        let (root, data) = try Self.place()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let database = try AviaryDatabase(folder: data)
        let run = RunID(generator: ULIDGenerator())
        try await database.write { db in
            try db.insertProject(
                Project(
                    id: "p-abc123", path: root + "/proj", name: "p", configValid: true,
                    createdAt: 1))
            try db.insertRun(
                Run(
                    id: run, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                    cwd: root + "/proj", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
                    cleanedAt: 5))
        }
        let cast = data.runFolder(run).path + "/terminal.cast"
        try FileManager.default.createDirectory(
            atPath: data.runFolder(run).path, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: cast, contents: Data("{}\n".utf8))
        let workspaces = LiveRunWorkspaces(
            data: data, forbidden: Self.forbidden(root), database: database)
        try await workspaces.discardRunFolder(run)
        #expect(FileManager.default.fileExists(atPath: cast))
    }

    /// A folder with neither a moved workspace, a checkpoint nor `cleanedAt` still goes.
    @Test func aFolderWithNoWorkStillGoes() async throws {
        let (root, data) = try Self.place()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let run = RunID(generator: ULIDGenerator())
        try FileManager.default.createDirectory(
            atPath: data.runFolder(run).path + "/baseline", withIntermediateDirectories: true)
        let workspaces = LiveRunWorkspaces(data: data, forbidden: Self.forbidden(root))
        try await workspaces.discardRunFolder(run)
        #expect(!FileManager.default.fileExists(atPath: data.runFolder(run).path))
    }
}
