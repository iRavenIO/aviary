import AviaryChanges
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Ruling L7: the coordinator starts the watcher of the Mac's copy once the baselines exist,
/// writes its notices as events and stops it at every end. Fakes on a temporary folder; nothing
/// reads the real `~/.aviary`.
@Suite struct RunMacCopyTests {
    /// The parts of `World`, with the fake watcher.
    final class Rig: Sendable {
        let root: URL
        let log = CallLog()
        let records: FakeRecords
        let config = FakeConfig()
        let workspaces: FakeWorkspaces
        let vms: FakeVMHost
        let relays: FakeRelays
        let watcher: FakeMacCopy
        let coordinator: RunCoordinator

        init(folders: [MacCopyFolder], syncFromMac: Bool = true) {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-maccopy-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: root.appendingPathComponent("vms"), withIntermediateDirectories: true)
            records = FakeRecords(log: log)
            workspaces = FakeWorkspaces(log: log, root: root)
            workspaces.macCopy.withLock { $0 = folders }
            vms = FakeVMHost(log: log, root: root)
            relays = FakeRelays(log: log)
            watcher = FakeMacCopy(log: log)
            var frozen = FrozenRunConfig(exclude: ["*.key"], configHash: "h")
            frozen.syncFromMac = syncFromMac
            config.set(frozen)
            let ids = ULIDGenerator()
            var parts = RunCoordinatorParts(
                records: records, projects: FakeProjects(path: World.projectPath, log: log),
                config: config, agents: FakeAgents(), images: FakeImages(log: log),
                workspaces: workspaces, vms: vms, relays: relays, freeBytes: { 50 << 30 },
                newRunID: { RunID(generator: ids) },
                timings: RunTimings(
                    helloReport: .milliseconds(150), readyWait: .milliseconds(300),
                    stopGrace: .milliseconds(300)),
                network: .developmentRelay)
            parts.macCopy = watcher
            coordinator = RunCoordinator(parts: parts)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func start() async throws -> RunLaunch {
            try await coordinator.start(
                StartRunRequest(
                    agentId: "claude-code", projectRoot: World.projectPath,
                    workingFolder: World.projectPath,
                    environment: ["TERM": "xterm", "LANG": "C.UTF-8", "LC_ALL": "C"],
                    arguments: ["--version"])
            ) { _ in }
        }

        func agentExits() {
            vms.firstChannels?.post(.agentExited(AgentExited(code: 0, signal: 0)))
            relays.handlers.withLock { $0 }?.exitDelivered(0, 0)
        }

        func waitUntil(_ check: () -> Bool) async -> Bool {
            for _ in 0..<200 {
                if check() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return check()
        }
    }

    static let folders = [
        MacCopyFolder(mac: World.projectPath, baseline: URL(fileURLWithPath: "/tmp/none"))
    ]

    @Test func theWatcherStartsAfterTheWorkspaceAndStopsAtTheEnd() async throws {
        let rig = Rig(folders: Self.folders)
        let launch = try await rig.start()
        let start = try #require(rig.watcher.starts.withLock { $0.first })
        #expect(start.run == launch.runId)
        #expect(start.folders == Self.folders)
        #expect(start.exclude == ["*.key"])
        let build = try #require(rig.log.index(of: "workspaces.build"))
        let begun = try #require(rig.log.index(of: "macCopy.start"))
        #expect(build < begun)

        // A notice reaches the run's records.
        let notice = MacCopyChange(
            runId: launch.runId.rawValue, count: 1,
            paths: [.init(folder: World.projectPath, path: "a.txt")])
        start.send(notice)
        #expect(await rig.waitUntil { rig.records.macCopyChanges.withLock { $0 } == [notice] })

        rig.agentExits()
        #expect(await rig.waitUntil { rig.watcher.stops.withLock { $0 }.count == 1 })
        #expect(rig.watcher.stops.withLock { $0 }.first == launch.runId)
        // After the stop, what the watcher still sends is not written.
        start.send(MacCopyChange(runId: launch.runId.rawValue, count: 0, paths: []))
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.records.macCopyChanges.withLock { $0 }.count == 1)
    }

    /// Next version plan, E4: the watcher gets the workspace only while
    /// `run.filesystem.syncFromMac` is on; off, it compares and writes nothing, as before.
    @Test(arguments: [true, false]) func theWorkspaceGoesToTheWatcherOnlyWhenTheRunSyncs(
        _ sync: Bool
    ) async throws {
        let workspace = URL(fileURLWithPath: "/tmp/none-workspace")
        let rig = Rig(
            folders: [
                MacCopyFolder(
                    mac: World.projectPath, baseline: URL(fileURLWithPath: "/tmp/none"),
                    workspace: workspace)
            ], syncFromMac: sync)
        _ = try await rig.start()
        let start = try #require(rig.watcher.starts.withLock { $0.first })
        #expect(start.folders.first?.workspace == (sync ? workspace : nil))
        rig.agentExits()
        #expect(await rig.waitUntil { rig.watcher.stops.withLock { $0 }.count == 1 })
    }

    /// Next version plan, E5: a further folder's copy is its own workspace; sync off clears it.
    @Test(arguments: [true, false]) func aFurtherFolderRefreshesItsCopyOnlyWhenTheRunSyncs(
        _ sync: Bool
    ) async throws {
        let copy = URL(fileURLWithPath: "/tmp/none-volume")
        let rig = Rig(
            folders: [
                MacCopyFolder(
                    mac: "/Users/dev/lib", baseline: copy, workspace: copy)
            ], syncFromMac: sync)
        _ = try await rig.start()
        let start = try #require(rig.watcher.starts.withLock { $0.first })
        #expect(start.folders.first?.workspace == (sync ? copy : nil))
        rig.agentExits()
        #expect(await rig.waitUntil { rig.watcher.stops.withLock { $0 }.count == 1 })
    }

    @Test func noFoldersStartNoWatcher() async throws {
        let rig = Rig(folders: [])
        _ = try await rig.start()
        #expect(rig.workspaces.macCopyAsked.withLock { $0 } == 1)
        #expect(!rig.log.has("macCopy.start"))
        rig.agentExits()
        #expect(await rig.waitUntil { rig.log.has("macCopy.stop") })
    }

    /// A watcher that can't start costs the run only the notice.
    @Test func aWatcherThatCantStartLeavesTheRunGoing() async throws {
        let rig = Rig(folders: Self.folders)
        rig.watcher.failStart.withLock { $0 = "Changes to the Mac's copy are not watched." }
        let launch = try await rig.start()
        #expect(rig.records.run(launch.runId)?.state == .running)
        rig.agentExits()
        #expect(await rig.waitUntil { rig.log.has("macCopy.stop") })
    }

    /// A failed start stops the watcher too.
    @Test func aFailedStartStopsTheWatcher() async throws {
        let rig = Rig(folders: Self.folders)
        rig.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = 1 } }
        }
        rig.config.set(FrozenRunConfig(configHash: "h", volumes: ["/Users/test/lib"]))
        await #expect(throws: AviaryError.self) { _ = try await rig.start() }
        #expect(rig.log.has("macCopy.start"))
        #expect(rig.log.has("macCopy.stop"))
    }

    /// The live watchers: one per run, stopped by `stopWatching`.
    @Test func theLiveWatchersKeepOnePerRun() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-maccopy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = root.appendingPathComponent("mac")
        let base = root.appendingPathComponent("base")
        for folder in [mac, base] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let live = LiveMacCopyWatchers(watchFileSystem: false)
        let run = RunID(generator: ULIDGenerator())
        let note = live.startWatching(
            run: run, folders: [MacCopyFolder(mac: mac.path, baseline: base)], exclude: [],
            vmLocalNames: [], send: { _ in })
        #expect(note == nil)
        #expect(live.watchedRuns == [run])
        live.stopWatching(run: run)
        #expect(live.watchedRuns.isEmpty)
        let refused = live.startWatching(
            run: run, folders: [MacCopyFolder(mac: mac.path, baseline: root)], exclude: [],
            vmLocalNames: [], send: { _ in })
        #expect(refused == nil)
        live.stopWatching(run: run)
        let missing = live.startWatching(
            run: run,
            folders: [MacCopyFolder(mac: mac.path, baseline: root.appendingPathComponent("x"))],
            exclude: [], vmLocalNames: [], send: { _ in })
        #expect(missing?.hasPrefix("Changes to the Mac's copy") == true)
        #expect(live.watchedRuns.isEmpty)
    }
}
