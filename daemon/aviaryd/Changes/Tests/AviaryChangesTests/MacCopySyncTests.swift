import AviaryKit
import AviaryWorkspace
import CoreServices
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryChanges

// The watcher brings Mac changes into the workspace (next version plan, E4). Temporary folders
// stand for the Mac's folder, the run's baseline and its workspace; nothing reads the real
// `~/.aviary` or Application Support. Events are fed by hand and the clock is stepped.

private final class SyncNotices: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MacCopyChange] = []
    func add(_ item: MacCopyChange) { lock.withLock { items.append(item) } }
    var all: [MacCopyChange] { lock.withLock { items } }
}

private final class SyncTimer: MacCopyTimer, @unchecked Sendable {
    private let lock = NSLock()
    private var time = 0.0
    private var waiting: [@Sendable () -> Void] = []
    private var asked: [Double] = []
    func now() -> Double { lock.withLock { time } }
    func after(_ seconds: Double, _ work: @escaping @Sendable () -> Void) {
        lock.withLock {
            asked.append(seconds)
            waiting.append(work)
        }
    }
    func advance(_ seconds: Double) { lock.withLock { time += seconds } }
    var delays: [Double] { lock.withLock { asked } }
    func fire(_ watcher: MacCopyWatcher) {
        let work = lock.withLock {
            let list = waiting
            waiting = []
            return list
        }
        for item in work { item() }
        watcher.waitIdle()
    }
}

private struct SyncFixture {
    let root: URL
    let mac: URL
    let base: URL
    let work: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-sync-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        mac = root.appendingPathComponent("mac", isDirectory: true)
        base = root.appendingPathComponent("base", isDirectory: true)
        work = root.appendingPathComponent("work", isDirectory: true)
        for folder in [mac, base, work] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    static let stamp = Date(timeIntervalSince1970: 1_700_000_000)

    func write(_ text: String, _ path: String, in folder: URL, time: Date = SyncFixture.stamp)
        throws
    {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
    }

    /// The same file on the Mac, in the baseline and in the workspace.
    func all(_ text: String, _ path: String) throws {
        for folder in [mac, base, work] { try write(text, path, in: folder) }
    }

    func read(_ path: String, in folder: URL) -> String? {
        guard
            let data = FileManager.default.contents(
                atPath: folder.appendingPathComponent(path).path)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func exists(_ path: String, in folder: URL) -> Bool {
        var info = stat()
        return lstat(folder.appendingPathComponent(path).path, &info) == 0
    }

    func macPath(_ relative: String) -> String { mac.path + "/" + relative }

    var syncing: MacCopyFolder { MacCopyFolder(mac: mac.path, baseline: base, workspace: work) }
    var comparing: MacCopyFolder { MacCopyFolder(mac: mac.path, baseline: base) }
}

@Suite(.serialized) struct MacCopySyncTests {
    private func make(
        _ f: SyncFixture, folder: MacCopyFolder? = nil, exclude: [String] = [],
        start: Bool = true, timer: SyncTimer, _ notices: SyncNotices
    ) throws -> MacCopyWatcher {
        let watcher = MacCopyWatcher(
            runId: RunID(generator: ULIDGenerator()), folders: [folder ?? f.syncing],
            exclusions: Exclusions(extraPatterns: exclude), vmLocalNames: ["node_modules"],
            timer: timer, sink: { notices.add($0) })
        if start { try watcher.start(watchFileSystem: false) }
        return watcher
    }

    /// Feeds one file event and runs the pass.
    private func pass(_ watcher: MacCopyWatcher, _ timer: SyncTimer, _ path: String) {
        watcher.note(eventPath: path)
        watcher.waitIdle()
        timer.fire(watcher)
    }

    @Test func aMacChangeReachesTheWorkspaceWithinOnePass() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "src/a.txt")
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("changed", "src/a.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("src/a.txt"))
        #expect(f.read("src/a.txt", in: f.work) == "changed")
        #expect(f.read("src/a.txt", in: f.base) == "changed")
        let notice = try #require(notices.all.last)
        #expect(notice.count == 0 && notice.paths.isEmpty)
        #expect(notice.synced == 1 && notice.conflicts.isEmpty)
    }

    @Test func aNewFileInANewFolderIsBroughtInByAScan() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("new", "lib/deep/n.txt", in: f.mac)
        watcher.note(
            eventPath: f.macPath("lib"),
            flags: FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(f.read("lib/deep/n.txt", in: f.work) == "new")
        #expect(f.read("lib/deep/n.txt", in: f.base) == "new")
        #expect(notices.all.last?.synced == 1)
    }

    @Test func theAgentsCopyIsAdoptedWhenItEqualsTheMac() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "a.txt")
        try f.write("same edit", "a.txt", in: f.work, time: Date())
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("same edit", "a.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("a.txt"))
        #expect(f.read("a.txt", in: f.base) == "same edit")
        #expect(notices.all.last?.count == 0)
    }

    @Test func aConflictIsListedAndNothingIsWritten() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "a.txt")
        try f.write("agent", "a.txt", in: f.work, time: Date())
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("mac", "a.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("a.txt"))
        #expect(f.read("a.txt", in: f.work) == "agent")
        #expect(f.read("a.txt", in: f.base) == "one")
        let notice = try #require(notices.all.last)
        #expect(notice.count == 1 && notice.synced == 0)
        #expect(notice.conflicts == [f.macPath("a.txt")])
        let event = try #require(notice.event(at: 1))
        #expect(MacCopyChange(event: event) == notice)
    }

    @Test func aMacDeletionRemovesTheFileOnlyWhenTheWorkspaceEqualsTheBaseline() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "gone.txt")
        try f.all("two", "kept.txt")
        try f.write("agent", "kept.txt", in: f.work, time: Date())
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try FileManager.default.removeItem(at: f.mac.appendingPathComponent("gone.txt"))
        try FileManager.default.removeItem(at: f.mac.appendingPathComponent("kept.txt"))
        watcher.note(eventPath: f.macPath("gone.txt"))
        watcher.note(eventPath: f.macPath("kept.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(!f.exists("gone.txt", in: f.work) && !f.exists("gone.txt", in: f.base))
        #expect(f.read("kept.txt", in: f.work) == "agent")
        #expect(f.read("kept.txt", in: f.base) == "two")
        let notice = try #require(notices.all.last)
        #expect(notice.synced == 1 && notice.conflicts == [f.macPath("kept.txt")])
    }

    /// E5: a further folder is read-only in the VM; its copy is the baseline and the workspace.
    @Test func aFurtherFolderCopyIsRefreshedInPlace() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        for folder in [f.mac, f.base] { try f.write("one", "lib/a.txt", in: folder) }
        let timer = SyncTimer()
        let notices = SyncNotices()
        let own = MacCopyFolder(mac: f.mac.path, baseline: f.base, workspace: f.base)
        let watcher = try make(f, folder: own, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("two", "lib/a.txt", in: f.mac, time: Date())
        try f.write("new", "lib/b.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("lib/a.txt"))
        pass(watcher, timer, f.macPath("lib/b.txt"))
        #expect(f.read("lib/a.txt", in: f.base) == "two")
        #expect(f.read("lib/b.txt", in: f.base) == "new")
        #expect(f.read("lib/a.txt", in: f.mac) == "two")
        let notice = try #require(notices.all.last)
        #expect(notice.count == 0)
        #expect(notice.synced >= 1)
    }

    @Test func theSettingOffBehavesAsToday() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "a.txt")
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, folder: f.comparing, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("changed", "a.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("a.txt"))
        #expect(f.read("a.txt", in: f.work) == "one")
        #expect(f.read("a.txt", in: f.base) == "one")
        let notice = try #require(notices.all.last)
        #expect(notice.count == 1 && notice.synced == 0 && notice.conflicts.isEmpty)
        #expect(notice.paths == [MacCopyChange.Path(folder: f.mac.path, path: "a.txt")])
        // The notice's own interval: the next tick waits 60 seconds, not 2.
        try f.write("again", "b.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("b.txt"))
        watcher.waitIdle()
        #expect(timer.delays.last == MacCopyWatcher.defaultInterval)
    }

    @Test func anExcludedOrVMLocalPathIsNeverWritten() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "secret.txt")
        try f.all("one", "node_modules/m.js")
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, exclude: ["secret.txt"], timer: timer, notices)
        defer { watcher.stop() }
        try f.write("mac", "secret.txt", in: f.mac, time: Date())
        try f.write("mac", "node_modules/m.js", in: f.mac, time: Date())
        try f.write("mac", ".git/config", in: f.mac, time: Date())
        for path in ["secret.txt", "node_modules/m.js", ".git/config"] {
            watcher.note(eventPath: f.macPath(path))
        }
        // A walk of every folder too.
        watcher.note(
            eventPath: f.mac.path,
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(f.read("secret.txt", in: f.work) == "one")
        #expect(f.read("secret.txt", in: f.base) == "one")
        #expect(f.read("node_modules/m.js", in: f.work) == "one")
        #expect(!f.exists(".git", in: f.work) && !f.exists(".git", in: f.base))
        #expect(notices.all.allSatisfy { $0.synced == 0 })
    }

    @Test func aLinkInTheWorkspaceIsNeverFollowed() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        let outside = f.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try f.write("outside", "t.txt", in: outside)
        try f.write("one", "a.txt", in: f.mac)
        try f.write("one", "a.txt", in: f.base)
        try FileManager.default.createSymbolicLink(
            atPath: f.work.appendingPathComponent("a.txt").path,
            withDestinationPath: outside.appendingPathComponent("t.txt").path)
        try FileManager.default.createDirectory(
            at: f.mac.appendingPathComponent("d"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: f.work.appendingPathComponent("d").path, withDestinationPath: outside.path)
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("mac", "a.txt", in: f.mac, time: Date())
        try f.write("mac", "d/t.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.note(eventPath: f.macPath("d/t.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(f.read("t.txt", in: outside) == "outside")
        #expect(f.read("a.txt", in: f.base) == "one")
        #expect(!f.exists("d/t.txt", in: f.base))
        #expect(notices.all.last?.synced == 0)
    }

    @Test func aPassNeverWritesWhileTheRunIsNotActive() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "a.txt")
        let timer = SyncTimer()
        let notices = SyncNotices()
        // Stopped after the event: the pending pass writes nothing.
        let watcher = try make(f, timer: timer, notices)
        try f.write("changed", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        watcher.stop()
        timer.fire(watcher)
        #expect(f.read("a.txt", in: f.work) == "one")
        #expect(f.read("a.txt", in: f.base) == "one")
        // Never started.
        let idle = try make(f, start: false, timer: timer, notices)
        pass(idle, timer, f.macPath("a.txt"))
        #expect(f.read("a.txt", in: f.work) == "one")
        #expect(notices.all.isEmpty)
    }

    @Test func theNoticeListsAtMostFiftyConflicts() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        let names = (0..<60).map { String(format: "c%02d.txt", $0) }
        for name in names {
            try f.all("one", name)
            try f.write("agent", name, in: f.work, time: Date())
        }
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        for name in names {
            try f.write("mac", name, in: f.mac, time: Date())
            watcher.note(eventPath: f.macPath(name))
        }
        watcher.waitIdle()
        timer.fire(watcher)
        let notice = try #require(notices.all.last)
        #expect(notice.count == 60)
        #expect(notice.conflicts.count == MacCopyChange.maxConflicts)
        #expect(notice.paths.count == MacCopyChange.maxPaths)
        #expect(notice.violation == nil)
    }

    @Test func passesRunEveryTwoSecondsAndTheNoticeKeepsItsInterval() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "a.txt")
        try f.all("one", "b.txt")
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("first", "a.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("a.txt"))
        #expect(notices.all.count == 1)
        timer.advance(3)
        try f.write("second", "b.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("b.txt"))
        watcher.waitIdle()
        #expect(timer.delays.last == 0.5)
        timer.fire(watcher)
        // Brought in at once; the notice waits for the rest of its 60 seconds.
        #expect(f.read("b.txt", in: f.work) == "second")
        #expect(notices.all.count == 1)
        #expect(timer.delays.last == MacCopyWatcher.defaultInterval - 3)
        timer.advance(57)
        timer.fire(watcher)
        #expect(notices.all.count == 2)
        #expect(notices.all.last?.synced == 2)
    }
}

// MARK: Stage E review fixes (S1, S2, N1, N3, N4)

extension MacCopySyncTests {
    private func makeWith(
        _ f: SyncFixture, gate: MacSyncGate? = nil, forbidden: [FolderIdentity] = [],
        maxTracked: Int = MacCopyWatcher.defaultMaxTracked, walkLimit: Int? = nil,
        baseFault: FaultPoint = .none, timer: SyncTimer, _ notices: SyncNotices
    ) throws -> MacCopyWatcher {
        let watcher = MacCopyWatcher(
            runId: RunID(generator: ULIDGenerator()), folders: [f.syncing],
            exclusions: Exclusions(extraPatterns: []), vmLocalNames: ["node_modules"],
            maxTracked: maxTracked, timer: timer, gate: gate, forbidden: forbidden,
            sink: { notices.add($0) })
        watcher.writerFaults = (.none, baseFault)
        if let walkLimit { watcher.walkLimit = walkLimit }
        try watcher.start(watchFileSystem: false)
        return watcher
    }

    /// Review S1, security negative test: the agent's X was live-applied (Mac, baseline and
    /// workspace hold X). An Undo puts O back on the Mac while it holds the gate; a pass then
    /// must not bring O over the agent's X. Once the baseline took O, the path is no change.
    @Test func anUndoHoldingTheGateKeepsTheAgentsFileInTheWorkspace() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("agent", "f.txt")
        let gate = MacSyncGate()
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try makeWith(f, gate: gate, timer: timer, notices)
        defer { watcher.stop() }
        gate.hold(watcher.runId)
        try f.write("old", "f.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("f.txt"))
        #expect(f.read("f.txt", in: f.work) == "agent")
        #expect(f.read("f.txt", in: f.base) == "agent")
        // The Undo gives the baseline the restored content, then lets go.
        try f.write("old", "f.txt", in: f.base)
        gate.release(watcher.runId)
        timer.fire(watcher)
        #expect(f.read("f.txt", in: f.work) == "agent")
        let notice = watcher.notice()
        #expect(notice.synced == 0 && notice.conflicts.isEmpty && notice.count == 0)
    }

    /// Review S1: a hold that begins after a path was planned stops its write, and the path is
    /// planned again from the new state at the next pass.
    @Test func aWriteIsRefusedWhenAHoldBeganAfterItsTicket() {
        let gate = MacSyncGate()
        let run = RunID(generator: ULIDGenerator())
        let ticket = gate.ticket(run)
        #expect(ticket != nil)
        gate.hold(run)
        #expect(gate.ticket(run) == nil)
        gate.release(run)
        var ran = false
        #expect(gate.write(run, ticket: ticket ?? 0) { ran = true } == nil)
        #expect(!ran)
        let fresh = gate.ticket(run) ?? 0
        #expect(gate.write(run, ticket: fresh) { ran = true } != nil)
        #expect(ran)
        // Another run's hold does not close this run's gate.
        gate.hold(RunID(generator: ULIDGenerator()))
        #expect(gate.ticket(run) == fresh)
    }

    /// Review S1: a hold waits for a sync write in progress to end.
    @Test func aHoldWaitsForAWriteInProgress() {
        let gate = MacSyncGate()
        let run = RunID(generator: ULIDGenerator())
        let returned = Mutex(false)
        let done = DispatchSemaphore(value: 0)
        _ = gate.write(run, ticket: gate.ticket(run) ?? 0) {
            DispatchQueue.global().async {
                gate.hold(run)
                returned.withLock { $0 = true }
                done.signal()
            }
            while !gate.isHeld(run) { sched_yield() }
            #expect(!returned.withLock { $0 })
        }
        done.wait()
        #expect(returned.withLock { $0 })
        gate.release(run)
    }

    /// Review S2: with the tracked set full, a Mac edit is still brought in at the next pass,
    /// and the walk of every folder runs at most once per notice interval.
    @Test func anOverflowedWatcherSyncsEventPathsAndWalksOncePerInterval() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        for name in ["c1.txt", "c2.txt", "c3.txt"] {
            try f.all("one", name)
            try f.write("agent", name, in: f.work, time: Date())
            try f.write("mac", name, in: f.mac, time: Date())
        }
        try f.all("one", "z.txt")
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try makeWith(f, maxTracked: 2, timer: timer, notices)
        defer { watcher.stop() }
        // A lost event: the first walk finds three conflicts, more than are tracked.
        watcher.note(
            eventPath: f.mac.path,
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(watcher.walks == 1)
        for second in 1...5 {
            timer.advance(2)
            try f.write("mac \(second)", "z.txt", in: f.mac, time: Date())
            pass(watcher, timer, f.macPath("z.txt"))
            #expect(f.read("z.txt", in: f.work) == "mac \(second)")
        }
        #expect(watcher.walks == 1)
        timer.advance(60)
        pass(watcher, timer, f.macPath("z.txt"))
        #expect(watcher.walks == 2)
        #expect(f.read("c1.txt", in: f.work) == "agent")
    }

    /// Review S2: a walk cut short by its entry limit marks the notice incomplete.
    @Test func aWalkCutAtItsLimitMarksTheNoticeIncomplete() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        for index in 0..<6 { try f.all("one", "f\(index).txt") }
        let timer = SyncTimer()
        let notices = SyncNotices()
        let cut = try makeWith(f, walkLimit: 3, timer: timer, notices)
        cut.note(
            eventPath: f.mac.path,
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        cut.waitIdle()
        timer.fire(cut)
        cut.stop()
        #expect(notices.all.last?.incomplete == true)
        let event = try #require(notices.all.last?.event(at: 1))
        #expect(MacCopyChange(event: event)?.incomplete == true)
        // The same folders with the walk's whole budget: not incomplete.
        let wholeTimer = SyncTimer()
        let full = try makeWith(f, timer: wholeTimer, SyncNotices())
        defer { full.stop() }
        full.note(
            eventPath: f.mac.path,
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        full.waitIdle()
        wholeTimer.fire(full)
        #expect(full.walks == 1 && full.notice().incomplete == false)
    }

    /// Review N1, security negative test: a forbidden folder inside the project is never read
    /// or written by the sync.
    @Test func aForbiddenFolderInTheProjectIsNeverSynced() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "secret/key.txt")
        var info = stat()
        #expect(stat(f.mac.appendingPathComponent("secret").path, &info) == 0)
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try makeWith(
            f, forbidden: [FolderIdentity(info)], timer: timer, notices)
        defer { watcher.stop() }
        try f.write("leaked", "secret/key.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("secret/key.txt"))
        #expect(f.read("secret/key.txt", in: f.work) == "one")
        #expect(f.read("secret/key.txt", in: f.base) == "one")
        #expect(notices.all.last?.synced == 0)
    }

    /// Review N3: when the baseline write fails once, a later pass repairs it with no new event.
    @Test func aFailedBaselineWriteIsRepairedAtTheNextPass() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "a.txt")
        let failures = Mutex(1)
        let fault = FaultPoint { call, _ in
            guard call == .rename || call == .createTemporary else { return nil }
            return failures.withLock { left in
                guard left > 0 else { return nil }
                left -= 1
                return EIO
            }
        }
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try makeWith(f, baseFault: fault, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("changed", "a.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("a.txt"))
        #expect(f.read("a.txt", in: f.work) == "changed")
        #expect(f.read("a.txt", in: f.base) == "one")
        timer.advance(2)
        timer.fire(watcher)
        #expect(f.read("a.txt", in: f.base) == "changed")
    }

    /// Review N4: a build-output folder is neither brought in nor listed as a conflict.
    @Test func aBuildOutputPathIsNeitherSyncedNorAConflict() throws {
        let f = try SyncFixture()
        defer { f.remove() }
        try f.all("one", "build/out.txt")
        try f.write("agent", "build/out.txt", in: f.work, time: Date())
        let timer = SyncTimer()
        let notices = SyncNotices()
        let watcher = try makeWith(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("mac", "build/out.txt", in: f.mac, time: Date())
        pass(watcher, timer, f.macPath("build/out.txt"))
        watcher.note(
            eventPath: f.mac.path,
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(f.read("build/out.txt", in: f.work) == "agent")
        #expect(f.read("build/out.txt", in: f.base) == "one")
        let notice = watcher.notice()
        #expect(notice.synced == 0 && notice.conflicts.isEmpty && notice.count == 0)
    }
}
