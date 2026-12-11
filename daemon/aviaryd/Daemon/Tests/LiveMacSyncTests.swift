import AviaryKit
import AviaryRuns
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryChanges
@testable import aviaryd

// `LiveMacSync` (next version plan, E6): "Take the Mac's" on a run's live Mac sync. Temporary
// folders stand for the Mac's project, the baseline and the workspace; events are fed by hand
// and the clock is stepped. Nothing reads the real `~/.aviary` or Application Support.

private final class StepTimer: MacCopyTimer, @unchecked Sendable {
    private let lock = NSLock()
    private var time = 0.0
    private var waiting: [@Sendable () -> Void] = []
    func now() -> Double { lock.withLock { time } }
    func after(_ seconds: Double, _ work: @escaping @Sendable () -> Void) {
        lock.withLock { waiting.append(work) }
    }
    func fire(_ watcher: MacCopyWatcher) {
        let work = lock.withLock {
            time += 120
            let list = waiting
            waiting = []
            return list
        }
        for item in work { item() }
        watcher.waitIdle()
    }
}

private final class Flag: Sendable {
    private let value = Mutex(true)
    func set(_ new: Bool) { value.withLock { $0 = new } }
    var isSet: Bool { value.withLock { $0 } }
}

private struct SyncRun {
    let root: URL
    let mac: URL
    let base: URL
    let work: URL
    let run = RunID(generator: ULIDGenerator())
    let timer = StepTimer()
    let watchers: LiveMacCopyWatchers
    let running = Flag()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-mac-sync-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        mac = root.appendingPathComponent("mac", isDirectory: true)
        base = root.appendingPathComponent("base", isDirectory: true)
        work = root.appendingPathComponent("work", isDirectory: true)
        for folder in [mac, base, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        watchers = LiveMacCopyWatchers(
            timer: timer, watchFileSystem: false, gate: MacSyncGate(), forbidden: [])
    }

    func remove() {
        watchers.stopWatching(run: run)
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ text: String, _ path: String, in folder: URL) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ path: String, in folder: URL) -> String? {
        FileManager.default.contents(atPath: folder.appendingPathComponent(path).path)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    func macPath(_ relative: String) -> String { mac.path + "/" + relative }

    var service: LiveMacSync {
        let running = running
        return LiveMacSync(isRunning: { _ in running.isSet }, watchers: watchers)
    }

    /// Starts the watcher and makes `path` a conflict the notice lists: base "one", the agent's
    /// "agent", the Mac's "mac".
    func startWithConflict(_ paths: [String]) throws -> MacCopyWatcher {
        for path in paths {
            try write("one", path, in: base)
            try write("agent", path, in: work)
        }
        let note = watchers.startWatching(
            run: run, folders: [MacCopyFolder(mac: mac.path, baseline: base, workspace: work)],
            exclude: [], vmLocalNames: [], send: { _ in })
        #expect(note == nil)
        let watcher = try #require(watchers.watcher(run))
        for path in paths {
            try write("mac", path, in: mac)
            pass(watcher, path)
        }
        return watcher
    }

    func pass(_ watcher: MacCopyWatcher, _ path: String) {
        watcher.recheck(projectPath: path)
        watcher.waitIdle()
        timer.fire(watcher)
    }

    func conflicts(_ watcher: MacCopyWatcher) -> [String] {
        watcher.takeTarget()?.notice.conflicts ?? []
    }
}

private func refused(_ body: () async throws(AviaryError) -> Void) async -> AviaryError? {
    do {
        try await body()
        return nil
    } catch {
        return error
    }
}

@Suite(.serialized) struct LiveMacSyncTests {
    @Test func aListedConflictTakesTheMacsVersionOnBothSides() async throws {
        let s = try SyncRun()
        defer { s.remove() }
        let watcher = try s.startWithConflict(["src/a.txt"])
        #expect(s.conflicts(watcher) == [s.macPath("src/a.txt")])
        try await s.service.takeMacVersion(run: s.run, path: s.macPath("src/a.txt"))
        #expect(s.read("src/a.txt", in: s.work) == "mac")
        #expect(s.read("src/a.txt", in: s.base) == "mac")
        // The watcher looks at the path again and no longer lists it.
        watcher.waitIdle()
        s.timer.fire(watcher)
        #expect(s.conflicts(watcher).isEmpty)
    }

    /// Security: only a path the notice lists can be forced; any other keeps the agent's file.
    @Test func aPathNotInTheConflictsIsRefused() async throws {
        let s = try SyncRun()
        defer { s.remove() }
        _ = try s.startWithConflict(["a.txt"])
        try s.write("one", "b.txt", in: s.base)
        try s.write("agent", "b.txt", in: s.work)
        try s.write("mac", "b.txt", in: s.mac)
        let error = await refused { () async throws(AviaryError) in
            try await s.service.takeMacVersion(run: s.run, path: s.macPath("b.txt"))
        }
        #expect(error?.code == .invalidState)
        #expect(s.read("b.txt", in: s.work) == "agent")
        #expect(s.read("b.txt", in: s.base) == "one")
    }

    /// Security: a path outside the project, or one that only reaches it by `..` or a doubled
    /// `/`, is refused by the mapping even if it were listed.
    @Test func aPathOutsideTheProjectIsRefused() async throws {
        let s = try SyncRun()
        defer { s.remove() }
        _ = try s.startWithConflict(["a.txt"])
        let root = s.mac.path
        for path in [
            "/etc/hosts", root, root + "/", root + "x/a.txt", root + "/../base/a.txt",
            root + "//a.txt", root + "/./a.txt", "relative/a.txt",
        ] {
            #expect(LiveMacSync.relative(path, root: root) == nil, "\(path)")
        }
        #expect(LiveMacSync.relative("/tmp/other/a.txt", root: "/tmp/mac") == nil)
        #expect(LiveMacSync.relative(root + "/src/a.txt", root: root) == "src/a.txt")
        let error = await refused { () async throws(AviaryError) in
            try await s.service.takeMacVersion(run: s.run, path: s.base.path + "/a.txt")
        }
        #expect(error?.code == .invalidState)
        #expect(s.read("a.txt", in: s.work) == "agent")
    }

    /// Security: a conflict reached through a link on the Mac side is never followed, so a
    /// file outside the project can't reach the VM.
    @Test func aPathWithALinkPartIsRefused() async throws {
        let s = try SyncRun()
        defer { s.remove() }
        let watcher = try s.startWithConflict(["sub/a.txt"])
        let path = s.macPath("sub/a.txt")
        #expect(s.conflicts(watcher) == [path])
        // The Mac's folder becomes a link to a folder outside the project.
        let outside = s.root.appendingPathComponent("outside", isDirectory: true)
        try s.write("secret", "a.txt", in: outside)
        try FileManager.default.removeItem(at: s.mac.appendingPathComponent("sub"))
        try FileManager.default.createSymbolicLink(
            at: s.mac.appendingPathComponent("sub"), withDestinationURL: outside)
        let error = await refused { () async throws(AviaryError) in
            try await s.service.takeMacVersion(run: s.run, path: path)
        }
        #expect(error?.code == .invalidState)
        #expect(s.read("sub/a.txt", in: s.work) == "agent")
        #expect(s.read("sub/a.txt", in: s.base) == "one")
    }

    @Test func aRunThatIsNotRunningIsRefused() async throws {
        let s = try SyncRun()
        defer { s.remove() }
        _ = try s.startWithConflict(["a.txt"])
        s.running.set(false)
        let stopped = await refused { () async throws(AviaryError) in
            try await s.service.takeMacVersion(run: s.run, path: s.macPath("a.txt"))
        }
        #expect(stopped?.code == .invalidState)
        // Running but no longer watched (the run's end has begun).
        s.running.set(true)
        s.watchers.stopWatching(run: s.run)
        let unwatched = await refused { () async throws(AviaryError) in
            try await s.service.takeMacVersion(run: s.run, path: s.macPath("a.txt"))
        }
        #expect(unwatched?.code == .invalidState)
        #expect(s.read("a.txt", in: s.work) == "agent")
        #expect(s.read("a.txt", in: s.base) == "one")
    }
}
