import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryRuns

/// Review of group D, findings 3 to 5: roots left out are reported, programs folders are not
/// shared by default, and the Desktop run and Direct runs do not refuse each other blindly.
@Suite(.serialized) struct DesktopRunConflictTests {
    private func finish(_ w: World, _ id: RunID) async {
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<800 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func writeSettings(_ home: DesktopRunTests.Home, _ roots: [String]) throws {
        let list = roots.map { "\"\($0)\"" }.joined(separator: ",")
        try Data("{\"roots\": [\(list)]}".utf8).write(
            to: URL(fileURLWithPath: DesktopRunTests.setup(home).settingsFile))
    }

    // MARK: Finding 3

    /// A refused root stays out of the run and is listed with its reason.
    @Test func aRefusedRootIsListedWithItsReason() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites", "Documents"])
        let bad = home.path + "/Sites"
        let w = DesktopRunTests.world(home, first: "Documents", refuse: [bad])
        let id = try await w.coordinator.ensureDesktopRun()
        let skipped = await w.coordinator.desktopSkippedRoots()
        #expect(skipped.map(\.path) == [bad])
        #expect(skipped.first?.reason.contains("is refused") == true)
        await finish(w, id)
    }

    /// While the Desktop run runs, the folder list is the run's own: the roots it opened and the
    /// ones it left out with the reason, as the app shows them.
    @Test func theFolderListOfARunningRunIsItsOwn() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites", "Documents"])
        let bad = home.path + "/Sites"
        let w = DesktopRunTests.world(home, first: "Documents", refuse: [bad])
        let id = try await w.coordinator.ensureDesktopRun()
        let now = try await w.coordinator.desktopRoots()
        #expect(now.running)
        #expect(now.roots == [home.path + "/Documents"])
        #expect(now.skipped.map(\.path) == [bad])
        #expect(now.skipped.first?.reason.contains("is refused") == true)
        await finish(w, id)
    }

    /// Settings opening must not walk every folder: with no run, no folder is opened (a folder
    /// the share rules would refuse is still listed, the rules apply at the start), and a path
    /// that is not a real folder is left out with its reason.
    @Test func theFolderListWithoutARunOpensNoFolder() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites"])
        let refused = home.path + "/Sites"
        let w = DesktopRunTests.world(home, first: "Sites", refuse: [refused])
        try writeSettings(home, [refused, home.path + "/Missing"])
        let now = try await w.coordinator.desktopRoots()
        #expect(!now.running)
        #expect(now.roots == [refused])  // refused folders are opened only at the start
        #expect(now.skipped.map(\.path) == [home.path + "/Missing"])
        #expect(now.skipped.first?.reason == "not a folder")
        #expect(w.workspaces.openedRootLists.withLock { $0.isEmpty })
    }

    /// Negative: when every root is refused the error says which and why.
    @Test func noRootLeftNamesTheSkippedOnes() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites"])
        let bad = home.path + "/Sites"
        let w = DesktopRunTests.world(home, first: "Sites", refuse: [bad])
        do {
            _ = try await w.coordinator.ensureDesktopRun()
            Issue.record("started")
        } catch {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains(bad))
        }
        #expect(w.records.runs.isEmpty)
    }

    /// Roots over the limit are listed as skipped, not dropped silently.
    @Test func rootsOverTheLimitAreListed() throws {
        let home = try DesktopRunTests.Home()
        let paths = (0...DesktopRun.maxRoots).map { "/f\($0)" }
        try writeSettings(home, paths)
        let setup = DesktopRunTests.setup(home)
        defer { try? FileManager.default.removeItem(atPath: setup.settingsFile) }
        let opened = try DesktopRun.open(
            setup: setup,
            openRoot: { (p: String) throws(AviaryError) in
                FakeRootsShare(urls: [URL(fileURLWithPath: p)])
            },
            heldBy: { _ in nil }, log: { _ in })
        #expect(opened.roots.count == DesktopRun.maxRoots)
        #expect(opened.skipped.map(\.path) == ["/f\(DesktopRun.maxRoots)"])
    }

    // MARK: Finding 4

    /// Negative: Applications (any case) and toolchain folders are not shared by default.
    @Test func programFoldersAreNotSharedByDefault() throws {
        let home = try DesktopRunTests.Home(
            folders: ["Applications", "applications2", "Go", "miniconda3", "Sites"])
        let chosen = DesktopRun.homeFolders(home.path)
        #expect(chosen == ["applications2", "Sites"].sorted().map { home.path + "/" + $0 })
    }

    // MARK: Finding 5

    /// A connection while the Desktop run ends does not fail with `conflict`: the new run
    /// starts once the old one has stopped.
    @Test func aConnectionDuringTheIdleEndStartsANewRun() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites"])
        let w = DesktopRunTests.world(home, first: "Sites", idle: .milliseconds(100))
        let first = try await w.coordinator.ensureDesktopRun()
        #expect(await until { w.daemonLogLines.contains { $0.contains("ending it") } })
        let second = try await w.coordinator.ensureDesktopRun()
        #expect(second != first)
        await finish(w, second)
    }
}

/// These two tests hold the standard test project, `ProtectedRoots` is one global list, so they
/// run in the suite of the Direct mount tests, one at a time with them.
extension RunDirectMountTests {
    private func writeDesktopSettings(_ home: DesktopRunTests.Home, _ roots: [String]) throws {
        let list = roots.map { "\"\($0)\"" }.joined(separator: ",")
        try Data("{\"roots\": [\(list)]}".utf8).write(
            to: URL(fileURLWithPath: DesktopRunTests.setup(home).settingsFile))
    }

    private func finishDesktop(_ w: World, _ id: RunID) async {
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    /// A root that another running Direct run holds is left out and listed; the run starts.
    @Test func aRootAnotherRunHoldsIsSkippedNotRefused() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites"])
        let held = World.projectPath
        try writeDesktopSettings(home, [held, home.path + "/Sites"])
        defer {
            try? FileManager.default.removeItem(atPath: DesktopRunTests.setup(home).settingsFile)
        }
        let w = DesktopRunTests.world(home, first: "Sites")
        _ = try await w.coordinator.start(w.request())
        let direct = try #require(w.onlyRun?.id)
        let id = try await w.coordinator.ensureDesktopRun()
        let skipped = await w.coordinator.desktopSkippedRoots()
        #expect(skipped.map(\.path) == [held])
        #expect(skipped.first?.reason.contains("overlaps") == true)
        w.agentExits()
        _ = await w.coordinator.end(of: direct)
        await finishDesktop(w, id)
    }

    /// Negative: a Direct run inside a Desktop root is refused, and the message names the
    /// Desktop run and how to stop it.
    @Test func aDirectRunInsideADesktopRootNamesTheDesktopRun() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites"])
        try writeDesktopSettings(home, [World.projectPath])
        defer {
            try? FileManager.default.removeItem(atPath: DesktopRunTests.setup(home).settingsFile)
        }
        let w = DesktopRunTests.world(home, first: "Sites")
        let id = try await w.coordinator.ensureDesktopRun()
        do {
            _ = try await w.coordinator.start(w.request())
            Issue.record("started")
        } catch {
            #expect(error.code == .conflict)
            #expect(error.message.contains("Desktop run"))
            #expect(error.message.contains("aviary stop \(id.rawValue)"))
        }
        await finishDesktop(w, id)
    }

}
