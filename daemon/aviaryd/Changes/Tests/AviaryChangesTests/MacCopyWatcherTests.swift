import AviaryKit
import AviaryWorkspace
import CoreServices
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

// The watcher of the Mac's copy. Temporary folders stand for the Mac's folder and
// the run's baseline; nothing reads the real `~/.aviary` or Application Support. Most tests feed
// the events by hand and step a manual clock; one uses real FSEvents.

private final class Notices: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MacCopyChange] = []
    func add(_ item: MacCopyChange) { lock.withLock { items.append(item) } }
    var all: [MacCopyChange] { lock.withLock { items } }
}

/// A clock that moves only when the test says, and a timer whose work runs when the test fires.
private final class ManualTimer: MacCopyTimer, @unchecked Sendable {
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
    /// Runs every waiting timer, then waits for the watcher's queue.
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

private struct Fixture {
    let root: URL
    let mac: URL
    let base: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-copy-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        mac = root.appendingPathComponent("mac", isDirectory: true)
        base = root.appendingPathComponent("base", isDirectory: true)
        for folder in [mac, base] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    static let stamp = Date(timeIntervalSince1970: 1_700_000_000)

    /// Writes `text` to `path` below `folder`, with a fixed time.
    func write(_ text: String, _ path: String, in folder: URL, time: Date = Fixture.stamp) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
    }

    /// The same file on the Mac and in the baseline.
    func both(_ text: String, _ path: String) throws {
        try write(text, path, in: mac)
        try write(text, path, in: base)
    }

    func macPath(_ relative: String) -> String { mac.path + "/" + relative }
}

@Suite(.serialized) struct MacCopyWatcherTests {
    private func make(
        _ fixture: Fixture, folders: [MacCopyFolder]? = nil, exclude: [String] = [],
        maxTracked: Int = MacCopyWatcher.defaultMaxTracked,
        interval: Double = MacCopyWatcher.defaultInterval,
        timer: ManualTimer,
        _ notices: Notices
    ) throws -> MacCopyWatcher {
        let watcher = MacCopyWatcher(
            runId: RunID(generator: ULIDGenerator()),
            folders: folders ?? [MacCopyFolder(mac: fixture.mac.path, baseline: fixture.base)],
            exclusions: Exclusions(extraPatterns: exclude), vmLocalNames: ["node_modules"],
            interval: interval, maxTracked: maxTracked, timer: timer, sink: { notices.add($0) })
        try watcher.start(watchFileSystem: false)
        return watcher
    }

    @Test func aChangedFileGivesANotice() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.both("one", "src/a.txt")
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("changed", "src/a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("src/a.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        let notice = try #require(notices.all.first)
        #expect(notices.all.count == 1)
        #expect(notice.count == 1)
        #expect(notice.paths == [MacCopyChange.Path(folder: f.mac.path, path: "src/a.txt")])
        let event = try #require(notice.event(at: 1))
        #expect(event.source == .hostVM && event.trust == .host)
        #expect(MacCopyChange(event: event) == notice)
    }

    @Test func aTouchWithTheSameContentGivesNone() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.both("same", "a.txt")
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("same", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.isEmpty)
    }

    @Test func aLargeFileWithAnotherTimeAndTheSameContentGivesNone() throws {
        let f = try Fixture()
        defer { f.remove() }
        let big = String(repeating: "x", count: 2 << 20)
        try f.both(big, "big.bin")
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write(big, "big.bin", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("big.bin"))
        watcher.waitIdle()
        timer.fire(watcher)
        // Up to 64 MiB the content decides, so the same content is no change.
        #expect(notices.all.isEmpty)
    }

    @Test func excludedGitAndVMLocalPathsGiveNone() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, exclude: ["secret.txt"], timer: timer, notices)
        defer { watcher.stop() }
        for path in [".git/config", "secret.txt", "node_modules/x.js", "sub/.git/HEAD", ".env"] {
            try f.write("new", path, in: f.mac, time: Date())
            watcher.note(eventPath: f.macPath(path))
        }
        // A folder event of an excluded folder is not walked either.
        watcher.note(
            eventPath: f.macPath(".git"),
            flags: FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.isEmpty)
    }

    /// A path with a bidi control would make the whole notice invalid: it is left out of the
    /// list but counted.
    @Test func aPathWithABidiControlIsLeftOutButCounted() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        let hidden = "evil\u{202E}txt.exe"
        for path in [hidden, "plain.txt"] {
            try f.write("new", path, in: f.mac)
            watcher.note(eventPath: f.macPath(path))
        }
        watcher.waitIdle()
        timer.fire(watcher)
        let notice = try #require(notices.all.first)
        #expect(notice.count == 2)
        #expect(notice.paths.map(\.path) == ["plain.txt"])
        #expect(notice.violation == nil)
    }

    @Test func moreThanTwentyPathsGiveTwentyAndTheCount() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        for index in 0..<25 {
            let path = String(format: "f%02d.txt", index)
            try f.write("new", path, in: f.mac)
            watcher.note(eventPath: f.macPath(path))
        }
        watcher.waitIdle()
        timer.fire(watcher)
        let notice = try #require(notices.all.first)
        #expect(notice.count == 25)
        #expect(notice.paths.count == MacCopyChange.maxPaths)
        #expect(notice.paths.first?.path == "f00.txt")
    }

    @Test func burstsWithinTwoSecondsGiveOneEvent() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, interval: 2, timer: timer, notices)
        defer { watcher.stop() }
        // Two bursts before the first notice: one event.
        for path in ["a.txt", "b.txt"] {
            try f.write("new", path, in: f.mac)
            watcher.note(eventPath: f.macPath(path))
        }
        watcher.waitIdle()
        timer.advance(0.3)
        try f.write("new", "c.txt", in: f.mac)
        watcher.note(eventPath: f.macPath("c.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [3])
        // Two more bursts within the next 2 seconds: one more event, not before 2 seconds.
        timer.advance(0.5)
        try f.write("new", "d.txt", in: f.mac)
        watcher.note(eventPath: f.macPath("d.txt"))
        watcher.waitIdle()
        timer.advance(0.5)
        try f.write("new", "e.txt", in: f.mac)
        watcher.note(eventPath: f.macPath("e.txt"))
        watcher.waitIdle()
        #expect(timer.delays.count == 2)
        #expect(abs((timer.delays.last ?? 0) - 1.5) < 0.001)
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [3, 5])
    }

    // The rate rule: the first notice at once, the next no sooner than 60 seconds later.

    @Test func theDefaultIntervalIsSixtySeconds() {
        #expect(MacCopyWatcher.defaultInterval == 60)
    }

    @Test func theFirstNoticeIsAtOnceAndALaterOneWaitsSixtySeconds() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("new", "a.txt", in: f.mac)
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        #expect((timer.delays.first ?? 99) <= 1)
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [1])
        // Ten seconds later more files change: the timer asks for the rest of the 60 seconds.
        timer.advance(10)
        for path in ["b.txt", "c.txt"] {
            try f.write("new", path, in: f.mac)
            watcher.note(eventPath: f.macPath(path))
        }
        watcher.waitIdle()
        #expect(abs((timer.delays.last ?? 0) - 50) < 0.001)
        // More changes in the quiet time make no further timer and no notice; the one trailing
        // send carries the newest count.
        timer.advance(20)
        try f.write("new", "d.txt", in: f.mac)
        watcher.note(eventPath: f.macPath("d.txt"))
        watcher.waitIdle()
        #expect(timer.delays.count == 2)
        #expect(notices.all.map(\.count) == [1])
        timer.advance(30)
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [1, 4])
    }

    @Test func noNoticeGoesOutWhenTheSetDidNotChangeInTheQuietTime() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.both("one", "a.txt")
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("two", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        timer.advance(5)
        // The file is written again with other text: still one differing file.
        try f.write("three", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        timer.advance(60)
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [1])
    }

    @Test func aReturnToZeroFollowsTheSameRule() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.both("one", "a.txt")
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("two", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        timer.advance(5)
        try f.write("one", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        #expect(abs((timer.delays.last ?? 0) - 55) < 0.001)
        timer.advance(55)
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [1, 0])
    }

    @Test func buildOutputFoldersAtAnyDepthAreNotCounted() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        let ignored = [
            ".build/x.o", "build/x.o", "target/debug/x", "DerivedData/a/b", "dist/x.js",
            ".next/cache/x", "pkg/__pycache__/x.pyc", "a/b/node_modules/m/x.js", "sub/.build/y",
        ]
        for path in ignored {
            try f.write("new", path, in: f.mac, time: Date())
            watcher.note(eventPath: f.macPath(path))
        }
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.isEmpty)
        // The walk leaves them out too, and still counts a normal file.
        try f.write("new", "src/real.txt", in: f.mac, time: Date())
        watcher.note(
            eventPath: f.macPath("src"),
            flags: FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated))
        watcher.note(
            eventPath: f.macPath(""),
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        watcher.waitIdle()
        timer.advance(60)
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [1])
        #expect(notices.all.first?.paths.map(\.path) == ["src/real.txt"])
    }

    @Test func aReturnToTheBaselineClears() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.both("one", "a.txt")
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("two", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        try f.write("one", "a.txt", in: f.mac, time: Date())
        watcher.note(eventPath: f.macPath("a.txt"))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.map(\.count) == [1, 0])
        #expect(notices.all.last?.paths.isEmpty == true)
    }

    /// Security negative test: a link out of the folder is compared by its text only, and a
    /// path through a linked folder is never reached.
    @Test func aLinkPointingOutsideIsNotRead() throws {
        let f = try Fixture()
        defer { f.remove() }
        let outside = f.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try f.write("secret", "secret.txt", in: outside)
        for folder in [f.mac, f.base] {
            try FileManager.default.createSymbolicLink(
                atPath: folder.appendingPathComponent("file-link").path,
                withDestinationPath: outside.appendingPathComponent("secret.txt").path)
            try FileManager.default.createSymbolicLink(
                atPath: folder.appendingPathComponent("folder-link").path,
                withDestinationPath: outside.path)
        }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        // The target changes; a watcher that followed the link would see a different file.
        try f.write("secret, changed and longer", "secret.txt", in: outside, time: Date())
        // A special file is never opened (a pipe would block a plain read).
        #expect(mkfifo(f.macPath("pipe"), 0o600) == 0)
        for path in ["file-link", "folder-link/secret.txt", "pipe"] {
            watcher.note(eventPath: f.macPath(path))
        }
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.isEmpty)
        // A link whose own text changed differs.
        try FileManager.default.removeItem(atPath: f.macPath("file-link"))
        try FileManager.default.createSymbolicLink(
            atPath: f.macPath("file-link"), withDestinationPath: "/elsewhere")
        watcher.note(eventPath: f.macPath("file-link"))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.map(\.paths) == [[.init(folder: f.mac.path, path: "file-link")]])
    }

    @Test func aFurtherFolderIsNamedInItsPaths() throws {
        let f = try Fixture()
        defer { f.remove() }
        let lib = f.root.appendingPathComponent("lib", isDirectory: true)
        let libBase = f.root.appendingPathComponent("lib-base", isDirectory: true)
        for folder in [lib, libBase] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(
            f,
            folders: [
                MacCopyFolder(mac: f.mac.path, baseline: f.base),
                MacCopyFolder(mac: lib.path, baseline: libBase),
            ], timer: timer, notices)
        defer { watcher.stop() }
        try f.write("new", "util.c", in: lib)
        watcher.note(eventPath: lib.path + "/util.c")
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.first?.paths == [.init(folder: lib.path, path: "util.c")])
    }

    @Test func aNewFolderIsWalked() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, timer: timer, notices)
        defer { watcher.stop() }
        try f.write("1", "pkg/a.txt", in: f.mac)
        try f.write("2", "pkg/deep/b.txt", in: f.mac)
        try f.write("3", "pkg/.git/c", in: f.mac)
        watcher.note(
            eventPath: f.macPath("pkg"),
            flags: FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed))
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.first?.paths.map(\.path) == ["pkg/a.txt", "pkg/deep/b.txt"])
    }

    /// A burst past the tracked set is walked and counted, with memory bounded by the cap.
    @Test func aBurstPastTheCapIsCountedByAWalk() throws {
        let f = try Fixture()
        defer { f.remove() }
        let timer = ManualTimer()
        let notices = Notices()
        let watcher = try make(f, maxTracked: 50, timer: timer, notices)
        defer { watcher.stop() }
        for index in 0..<120 {
            let path = "n\(index).txt"
            try f.write("new", path, in: f.mac)
            watcher.note(eventPath: f.macPath(path))
        }
        watcher.waitIdle()
        timer.fire(watcher)
        let notice = try #require(notices.all.last)
        #expect(notice.count == 120)
        #expect(notice.paths.count == MacCopyChange.maxPaths)
        // Files going back below the cap: the next walk counts exactly again.
        for index in 0..<100 {
            try FileManager.default.removeItem(atPath: f.macPath("n\(index).txt"))
            watcher.note(eventPath: f.macPath("n\(index).txt"))
        }
        watcher.waitIdle()
        timer.fire(watcher)
        #expect(notices.all.last?.count == 20)
    }

    /// Real FSEvents: a change gives a notice, and after `stop` nothing more comes.
    @Test func stopEndsTheStream() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.both("one", "a.txt")
        let notices = Notices()
        let watcher = MacCopyWatcher(
            runId: RunID(generator: ULIDGenerator()),
            folders: [MacCopyFolder(mac: f.mac.path, baseline: f.base)],
            exclusions: Exclusions(), interval: 0.2, settle: 0.1, sink: { notices.add($0) })
        try watcher.start()
        try await Task.sleep(for: .milliseconds(300))
        // On a busy machine the stream can begin late and miss a change, so the change is repeated.
        let deadline = Date().addingTimeInterval(60)
        var round = 0
        while notices.all.isEmpty && Date() < deadline {
            if round % 40 == 0 {
                try f.write("change \(round)", "a.txt", in: f.mac, time: Date())
            }
            round += 1
            try await Task.sleep(for: .milliseconds(50))
        }
        watcher.stop()
        let heard = notices.all.map(\.count)
        #expect(!heard.isEmpty && heard.allSatisfy { $0 == 1 })
        try f.write("new", "b.txt", in: f.mac, time: Date())
        try await Task.sleep(for: .milliseconds(1500))
        #expect(notices.all.count == heard.count)
    }

    @Test func aMissingBaselineRefusesTheStart() throws {
        let f = try Fixture()
        defer { f.remove() }
        let watcher = MacCopyWatcher(
            runId: RunID(generator: ULIDGenerator()),
            folders: [
                MacCopyFolder(mac: f.mac.path, baseline: f.root.appendingPathComponent("none"))
            ], exclusions: Exclusions(), sink: { _ in })
        #expect(throws: AviaryError.self) { try watcher.start(watchFileSystem: false) }
    }
}
