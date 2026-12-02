import AviaryKit
import AviaryStorage
import AviaryVM
import AviaryWorkspace
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

// M2b task 8: the folder probe, the tracked excluded warning in the banner, and the pause state
// of a run. Nothing here reads or writes the real `~/.aviary` or the real data folder.

/// A home, a data folder and a project under a temporary folder.
private final class LiveWorld {
    let root: String
    let data: DataFolder
    let forbidden: ForbiddenFolders

    init() throws {
        root = NSTemporaryDirectory() + "aviary-wiring-\(UUID().uuidString)"
        let fm = FileManager.default
        try fm.createDirectory(
            atPath: root + "/home/Projects/web", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/home/Projects/web/README.md", contents: Data("hi\n".utf8))
        data = try DataFolder.open(
            home: URL(fileURLWithPath: root + "/home", isDirectory: true),
            storageRoot: root + "/data")
        try fm.createDirectory(atPath: root + "/sys", withIntermediateDirectories: true)
        forbidden = ForbiddenFolders(
            homeFolder: root + "/home", configRoot: root + "/home/.aviary",
            dataFolder: root + "/data", systemFolders: [root + "/sys"])
    }

    deinit {
        chmod(root + "/home/Projects/locked", 0o700)
        try? FileManager.default.removeItem(atPath: root)
    }

    var project: String { root + "/home/Projects/web" }
}

@Suite struct RunWiringTests {
    // MARK: Folder probe (plan ruling T6)

    /// Security negative test: the probe runs before the project root is opened.
    @Test func openProjectAsksTheProbeFirst() throws {
        let world = try LiveWorld()
        let asked = Mutex<[String]>([])
        let workspaces = LiveRunWorkspaces(
            data: world.data, forbidden: world.forbidden,
            folderProbe: { (path: String) throws(AviaryError) in
                asked.withLock { $0.append(path) }
                throw AviaryError(.shareRefused, message: "Aviary can't read \(path).")
            })
        do {
            _ = try workspaces.openProject(path: world.project)
            Issue.record("A project the probe refused was opened.")
        } catch {
            #expect(error.code == .shareRefused)
            #expect(error.message == "Aviary can't read \(world.project).")
        }
        #expect(asked.withLock { $0 } == [world.project])
    }

    /// Security negative test: the live probe refuses a folder the daemon cannot read, with the
    /// sentence of ruling T6 (exit 69), not the share check's own.
    @Test func anUnreadableProjectIsRefusedWithTheProbeSentence() throws {
        let world = try LiveWorld()
        let locked = world.root + "/home/Projects/locked"
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: true)
        chmod(locked, 0)
        let workspaces = LiveRunWorkspaces(data: world.data, forbidden: world.forbidden)
        do {
            _ = try workspaces.openProject(path: locked)
            Issue.record("An unreadable project was opened.")
        } catch {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains("Aviary can't read \(locked)."))
            #expect(error.message.contains("Privacy & Security, Files and Folders"))
        }
        // A readable project passes the probe and is opened.
        try workspaces.openProject(path: world.project).close()
    }

    @Test func aRefusedProbeEndsTheRunBeforeAnyVMBoots() async throws {
        let w = World()
        let refusal = AviaryError(.shareRefused, message: "Aviary can't read the project.")
        // The second open is the one just before the VM would start.
        w.workspaces.failOpenFromCall.withLock { $0 = 2 }
        w.workspaces.failOpen.withLock { $0 = refusal }
        do {
            _ = try await w.startRunning()
            Issue.record("A refused project started.")
        } catch let error as AviaryError {
            #expect(error.code == .shareRefused)
            #expect(error.message == refusal.message)
        }
        #expect(!w.log.has("vms.start"))
        #expect(w.onlyRun?.state == .failed)
    }

    // MARK: Tracked excluded files (plan ruling T7)

    @Test func theBannerShowsTheTrackedExcludedWarning() async throws {
        let w = World()
        let warning = "1 file tracked now matches an excluded pattern. It is removed: .env."
        w.workspaces.outcome.withLock { $0.trackedExcludedWarning = warning }
        let started = try await w.startRunning()
        let line = "Aviary \u{25B8} " + warning
        #expect(started.banner.split(separator: "\n").contains { $0 == line })
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func noWarningNoLine() {
        let lines = RunBanner.lines(
            agent: "A", project: "p", imageVersion: 1, config: FrozenRunConfig(),
            workspace: RunWorkspaceOutcome(), network: .none)
        #expect(lines.count == 2)
        let with = RunBanner.lines(
            agent: "A", project: "p", imageVersion: 1, config: FrozenRunConfig(),
            workspace: RunWorkspaceOutcome(trackedExcludedWarning: "w"), network: .none)
        #expect(with.last == "Aviary \u{25B8} w")
    }

    // MARK: Pause (plan ruling T5)

    @Test func aPausedVMMakesTheRunPausedAndAResumeMakesItRunning() async throws {
        let w = World()
        let started = try await w.startRunning()
        let vm = try #require(w.onlyRun?.vmId)

        await w.coordinator.vmPauseChanged(paused: [vm])
        #expect(w.onlyRun?.state == .paused)
        #expect(await w.coordinator.isPaused(started.runId))
        // A second report of the same set changes nothing.
        await w.coordinator.vmPauseChanged(paused: [vm, "vm-other"])
        #expect(w.records.history(started.runId).filter { $0 == .paused }.count == 1)

        await w.coordinator.vmPauseChanged(paused: [])
        #expect(w.onlyRun?.state == .running)
        #expect(await !w.coordinator.isPaused(started.runId))

        await w.coordinator.vmPauseChanged(paused: [vm])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.onlyRun?.state == .completed)
        #expect(await !w.coordinator.isPaused(started.runId))
    }

    @Test func anotherVMsPauseLeavesTheRunRunning() async throws {
        let w = World()
        let started = try await w.startRunning()
        await w.coordinator.vmPauseChanged(paused: ["vm-other"])
        #expect(w.onlyRun?.state == .running)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// While the record of Paused is refused, the run stays Running and ends as before.
    @Test func aRefusedPauseRecordLeavesTheRunRunning() async throws {
        let w = World()
        let started = try await w.startRunning()
        let vm = try #require(w.onlyRun?.vmId)
        w.records.failMove.withLock { _ = $0.insert(started.runId) }
        await w.coordinator.vmPauseChanged(paused: [vm])
        #expect(w.onlyRun?.state == .running)
        #expect(await !w.coordinator.isPaused(started.runId))
        w.records.failMove.withLock { $0 = [] }
        w.agentExits(code: 3)
        _ = await w.coordinator.end(of: started.runId)
        #expect(w.onlyRun?.state == .completed)
    }
}
