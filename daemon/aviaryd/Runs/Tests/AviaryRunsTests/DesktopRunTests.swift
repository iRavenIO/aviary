import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The per-user Desktop run (desktop SSH plan, section 9.1, task D3c): the choice of folders,
/// one run for concurrent callers, and its end after the last SSH connection.
@Suite(.serialized) struct DesktopRunTests {
    /// A home folder with the named folders (a trailing `/` is a folder), files and links.
    final class Home: Sendable {
        let url: URL
        init(folders: [String] = [], files: [String] = []) throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-desktop-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            for name in folders {
                try FileManager.default.createDirectory(
                    at: url.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            for name in files {
                try Data().write(to: url.appendingPathComponent(name))
            }
        }
        var path: String { url.path }
        func link(_ name: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(
                atPath: url.appendingPathComponent(name).path, withDestinationPath: target)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    static func setup(_ home: Home) -> DesktopRunSetup {
        DesktopRunSetup(home: home.path, settingsFile: home.path + "-desktop.json")
    }

    static func roots(
        _ home: Home, refuse: Set<String> = [], settings: String? = nil
    ) throws -> (roots: [String], log: [String]) {
        let setup = setup(home)
        if let settings {
            try Data(settings.utf8).write(to: URL(fileURLWithPath: setup.settingsFile))
        }
        defer { try? FileManager.default.removeItem(atPath: setup.settingsFile) }
        let log = Mutex<[String]>([])
        let chosen = try DesktopRun.roots(
            setup: setup,
            accept: { (path: String) throws(AviaryError) in
                guard path.hasPrefix("/"), !refuse.contains(path) else {
                    throw AviaryError(.shareRefused, message: "refused")
                }
            },
            log: { line in log.withLock { $0.append(line) } })
        return (chosen, log.withLock { $0 })
    }

    // MARK: Roots

    @Test func theRootsAreTheVisibleRealFoldersOfTheHomeInOrder() throws {
        let home = try Home(
            folders: ["Sites", "Documents", "Desktop", ".ssh", ".aviary", "Library", "bin"],
            files: ["notes.txt", ".zshrc"])
        let (chosen, log) = try Self.roots(home)
        #expect(chosen == ["Desktop", "Documents", "Sites"].map { home.path + "/" + $0 })
        #expect(log.isEmpty)
    }

    /// Negative: a link to a folder is not a root, even a visible one; neither is a file.
    @Test func aSymlinkIsNotARoot() throws {
        let outside = try Home(folders: ["secret"])
        let home = try Home(folders: ["Sites"])
        try home.link("Linked", to: outside.path + "/secret")
        try home.link("Dangling", to: "/nonexistent-aviary-test")
        let (chosen, _) = try Self.roots(home)
        #expect(chosen == [home.path + "/Sites"])
    }

    /// Negative: dot folders, Library and bin never reach the share check.
    @Test func hiddenLibraryAndBinAreNeverOffered() throws {
        let home = try Home(folders: [".ssh", ".aviary", ".config", "Library", "bin", "Work"])
        let offered = Mutex<[String]>([])
        _ = try DesktopRun.roots(
            setup: Self.setup(home),
            accept: { (path: String) throws(AviaryError) in
                offered.withLock { $0.append(path) }
            },
            log: { _ in })
        #expect(offered.withLock { $0 } == [home.path + "/Work"])
    }

    /// Negative: a folder the share rules refuse is skipped with one line, the others stay.
    @Test func aRefusedFolderIsSkippedWithOneLine() throws {
        let home = try Home(folders: ["A", "B", "C"])
        let (chosen, log) = try Self.roots(home, refuse: [home.path + "/B"])
        #expect(chosen == [home.path + "/A", home.path + "/C"])
        #expect(log.count == 1)
        #expect(log.first?.contains(home.path + "/B") == true)
    }

    /// Negative: at most 32 roots, the first 32 by name.
    @Test func theListIsCappedAt32() throws {
        let names = (0..<40).map { String(format: "f%02d", $0) }
        let home = try Home(folders: names)
        let (chosen, log) = try Self.roots(home)
        #expect(chosen.count == 32)
        #expect(chosen.last == home.path + "/f31")
        #expect(log.count == 1)
    }

    @Test func theSettingsFileReplacesTheList() throws {
        let home = try Home(folders: ["A", "B"])
        let only = home.path + "/B"
        let (chosen, _) = try Self.roots(home, settings: "{\"roots\": [\"\(only)\"]}")
        #expect(chosen == [only])
    }

    /// Negative: a listed folder is checked like any other; a relative path and a refused one
    /// are skipped, and what is left is used.
    @Test func theSettingsFileIsValidatedTheSameWay() throws {
        let home = try Home(folders: ["A", "B"])
        let a = home.path + "/A"
        let b = home.path + "/B"
        let (chosen, log) = try Self.roots(
            home, refuse: [b], settings: "{\"roots\": [\"\(a)\", \"rel/path\", \"\(b)\", \"\(a)\"]}"
        )
        #expect(chosen == [a])
        #expect(log.count == 2)
    }

    /// Negative: a settings file that is not valid never falls back to the wide default.
    @Test func aBrokenSettingsFileRefusesTheStart() throws {
        let home = try Home(folders: ["A"])
        for text in ["not json", "{}", "{\"roots\": \"x\"}", "{\"roots\": [1]}"] {
            #expect(throws: AviaryError.self) { _ = try Self.roots(home, settings: text) }
        }
    }

    @Test func noRootLeftRefusesTheStart() throws {
        let home = try Home(folders: [".ssh"], files: ["a"])
        #expect(throws: AviaryError.self) { _ = try Self.roots(home) }
    }

    @Test func theSettingsFileIsNeverCreated() throws {
        let home = try Home(folders: ["A"])
        _ = try Self.roots(home)
        #expect(!FileManager.default.fileExists(atPath: Self.setup(home).settingsFile))
    }

    // MARK: The run

    static func world(
        _ home: Home, first: String, idle: Duration = .seconds(30 * 60), refuse: Set<String> = []
    ) -> World {
        // The fake project service answers with one path: the first root, as the real one does.
        let w = World(
            sshPublicKey: { RunSSHTests.key }, desktop: setup(home), desktopIdle: idle,
            projectPath: home.path + "/" + first)
        var config = FrozenRunConfig(configHash: "hash-1")
        config.filesystemMode = .direct
        w.config.set(config)
        w.vms.onStart.withLock { slot in
            slot = { channels in
                channels.helloProtocol.withLock { $0 = GuestProtocol.firstSSHProtocol }
            }
        }
        w.workspaces.refusedRoots.withLock { $0 = refuse }
        return w
    }

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func configure(_ w: World) -> ConfigureRun? {
        for message in w.vms.firstChannels?.sent ?? [] {
            if case .configureRun(let configure) = message { return configure }
        }
        return nil
    }

    private func finish(_ w: World, _ id: RunID) async {
        for guest in w.vms.firstChannels?.sshGuests.withLock({ $0 }) ?? [] { Darwin.close(guest) }
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    @Test func theRunSharesTheRootsRunsAProgramThatWaitsAndHasTheGate() async throws {
        let home = try Home(folders: ["Sites", "Documents", ".ssh"])
        let w = Self.world(home, first: "Documents")
        let id = try await w.coordinator.ensureDesktopRun()
        let configure = try #require(configure(w))
        #expect(configure.argv == ["/bin/sleep", "infinity"])
        #expect(
            configure.directRoots.map(\.mountPath)
                == [home.path + "/Documents", home.path + "/Sites"])
        #expect(configure.ssh != nil)
        #expect(configure.filesystemMode == .direct)
        #expect(w.onlyRun?.title == "Claude Desktop")
        // The share check ran once per folder, then once for the whole list at the start.
        #expect(
            w.workspaces.openedRootLists.withLock { $0 }
                == [
                    [home.path + "/Documents"], [home.path + "/Sites"],
                    [home.path + "/Documents", home.path + "/Sites"],
                ])
        await finish(w, id)
    }

    /// Two callers at the same time start one run.
    @Test func twoConcurrentEnsuresStartOneRun() async throws {
        let home = try Home(folders: ["Sites"])
        let w = Self.world(home, first: "Sites")
        async let first = w.coordinator.ensureDesktopRun()
        async let second = w.coordinator.ensureDesktopRun()
        let (a, b) = try await (first, second)
        #expect(a == b)
        #expect(w.records.runs.count == 1)
        await finish(w, a)
    }

    @Test func openDesktopSSHStartsThenReuses() async throws {
        let home = try Home(folders: ["Sites"])
        let w = Self.world(home, first: "Sites")
        let first = try await w.coordinator.openDesktopSSH()
        let second = try await w.coordinator.openDesktopSSH()
        let id = try #require(w.records.runs.first?.id)
        #expect(w.records.runs.count == 1)
        #expect(await w.coordinator.sshCount(id) == 2)
        first.close()
        second.close()
        await finish(w, id)
    }

    /// Negative: a client's request cannot make the daemon's Desktop run: a normal start keeps
    /// the agent's own program, whatever the request says.
    @Test func aClientStartIsNeverTheDesktopRun() async throws {
        let w = World()
        var request = w.request()
        request.ssh = true
        _ = try await w.coordinator.start(request)
        let configure = try #require(configure(w))
        #expect(configure.argv.first == "claude")
        #expect(w.onlyRun?.title != "Claude Desktop")
        w.agentExits()
        _ = await w.coordinator.end(of: try #require(w.onlyRun?.id))
    }

    /// Negative: a request whose first root is not the project, or with volumes, is refused
    /// before a run exists.
    @Test func aBadDirectRootsRequestIsRefused() async throws {
        let w = World()
        var request = w.request()
        request.directRoots = ["/Users/test/other", World.projectPath]
        do {
            _ = try await w.coordinator.start(request)
            Issue.record("started")
        } catch {
            #expect(error.code == .configInvalid)
        }
        request.directRoots = [World.projectPath]
        request.volumes = ["/Users/test/v"]
        do {
            _ = try await w.coordinator.start(request)
            Issue.record("started")
        } catch {
            #expect(error.code == .configInvalid)
        }
        #expect(w.records.runs.isEmpty)
    }

    /// Negative: roots never go with an Isolated copy, whatever the configuration resolves to.
    @Test func rootsWithAnIsolatedConfigurationAreRefused() async throws {
        let w = World()
        var request = w.request()
        request.directRoots = [World.projectPath]
        do {
            _ = try await w.coordinator.start(request)
            Issue.record("started")
        } catch {
            #expect(error.code == .configInvalid)
        }
        #expect(w.records.runs.isEmpty)
    }

    /// Negative: with no setup this build has no Desktop run.
    @Test func noSetupNoDesktopRun() async throws {
        let w = World()
        do {
            _ = try await w.coordinator.ensureDesktopRun()
            Issue.record("started")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(w.records.runs.isEmpty)
    }

    // MARK: Lifetime

    /// The run ends after the idle time with no connection, and not before.
    @Test func theRunEndsAfterTheLastConnectionClosed() async throws {
        let home = try Home(folders: ["Sites"])
        let w = Self.world(home, first: "Sites", idle: .milliseconds(600))
        let connection = try await w.coordinator.openDesktopSSH()
        let id = try #require(w.records.runs.first?.id)
        // Longer than the idle time, with the connection open: the run stays.
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(w.onlyRun?.state == .running)
        #expect(await w.coordinator.sshCount(id) == 1)
        connection.close()
        // Not at once.
        try await Task.sleep(for: .milliseconds(150))
        #expect(w.onlyRun?.state == .running)
        #expect(await until { w.onlyRun?.state != .running })
        #expect(w.daemonLogLines.contains { $0.contains("no SSH connection for a while") })
        await finish(w, id)
    }

    /// A connection that opens in the idle time keeps the run.
    @Test func aNewConnectionCancelsTheEnd() async throws {
        let home = try Home(folders: ["Sites"])
        let w = Self.world(home, first: "Sites", idle: .milliseconds(600))
        let first = try await w.coordinator.openDesktopSSH()
        let id = try #require(w.records.runs.first?.id)
        first.close()
        try await Task.sleep(for: .milliseconds(300))
        let second = try await w.coordinator.openDesktopSSH()
        try await Task.sleep(for: .milliseconds(1_000))
        #expect(w.onlyRun?.state == .running)
        second.close()
        await finish(w, id)
    }
}
