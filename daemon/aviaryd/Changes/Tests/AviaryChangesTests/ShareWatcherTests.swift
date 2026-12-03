import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

// The share watcher (E70). Real FSEvents on a temporary folder; the debounce is short so the
// tests are quick. Nothing reads the real `~/.aviary`.

private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ShareChange] = []
    func add(_ change: ShareChange) {
        lock.lock()
        items.append(change)
        lock.unlock()
    }
    var all: [ShareChange] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
    func paths() -> [String] { all.map(\.path) }
}

@Suite(.serialized) struct ShareWatcherTests {
    private func folder() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.resolvingSymlinksInPath()
    }

    private func make(
        _ root: URL, debounce: TimeInterval = 0.15, exclusions: Exclusions = Exclusions(),
        _ collector: Collector
    ) -> ShareWatcher {
        ShareWatcher(
            root: root, runId: RunID(generator: ULIDGenerator()), exclusions: exclusions,
            debounce: debounce, sink: { collector.add($0) })
    }

    /// Waits until `check` holds, up to `seconds`.
    private func wait(_ seconds: Double = 8, _ check: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if check() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return check()
    }

    private func listing(_ root: URL) -> [String] {
        var lines: [String] = []
        let walker = FileManager.default.enumerator(atPath: root.path)
        while let name = walker?.nextObject() as? String {
            var info = stat()
            guard lstat(root.path + "/" + name, &info) == 0 else { continue }
            lines.append("\(name) \(info.st_mode) \(info.st_size) \(info.st_mtimespec.tv_nsec)")
        }
        return lines.sorted()
    }

    // H1: the `.git` skip and the exclusions see the parts by byte.
    @Test func ignoreChecksSplitByByte() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let watcher = make(root, Collector())
        #expect(watcher.isIgnored("k\u{600}/id_ed25519"))
        #expect(watcher.isIgnored("k\u{600}/.git/config"))
        #expect(watcher.isIgnored("k/\u{301}x/.env"))
        #expect(!watcher.isIgnored("k\u{600}/readme.txt"))
        #expect(watcher.relativePath(of: root.path + "/a\u{600}/../b") == nil)
    }

    // M1: stop() does not wait for a scan to finish, and the scan ends early.
    @Test func stopDoesNotWaitForARunningScan() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let slow = Collector()
        let watcher = ShareWatcher(
            root: root, runId: RunID(generator: ULIDGenerator()), exclusions: Exclusions(),
            debounce: 0.05,
            sink: {
                slow.add($0)
                Thread.sleep(forTimeInterval: 0.2)
            })
        for index in 0..<40 {
            try Data("v\(index)".utf8).write(to: root.appendingPathComponent("f\(index).txt"))
        }
        watcher.rescan()
        #expect(await wait { slow.all.count >= 1 })
        let began = Date()
        watcher.stop()
        let took = Date().timeIntervalSince(began)
        // A full scan would take about 8 seconds.
        #expect(took < 2, "stop waited \(took) seconds")
        let seen = slow.all.count
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(slow.all.count == seen, "the scan went on after stop")
        #expect(seen < 40)
    }

    @Test func aBurstOfEventsForOnePathGivesOneChange() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("v1".utf8).write(to: root.appendingPathComponent("a.txt"))
        let sink = Collector()
        let watcher = make(root, debounce: 0.5, sink)
        for _ in 0..<6 { watcher.submit(relative: "a.txt", hints: []) }
        #expect(sink.all.isEmpty, "nothing before the quiet period ends")
        #expect(await wait { sink.all.count == 1 })
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(sink.all.count == 1)
        #expect(sink.all.first?.path == "a.txt")
        watcher.stop()
    }

    @Test func createChangeAndDeleteAreSeen() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let sink = Collector()
        let watcher = make(root, sink)
        try watcher.start()
        defer { watcher.stop() }
        let file = root.appendingPathComponent("dir/n.txt")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: file)
        #expect(await wait { sink.paths().contains("dir/n.txt") })
        let first = sink.all.last { $0.path == "dir/n.txt" }
        #expect(
            first?.file == .regular(Data("one".utf8), hash: ContentHash.sha256Hex("one"), size: 3))

        try Data("two!".utf8).write(to: file)
        #expect(
            await wait {
                sink.all.contains {
                    $0.path == "dir/n.txt"
                        && $0.file
                            == .regular(
                                Data("two!".utf8), hash: ContentHash.sha256Hex("two!"), size: 4)
                }
            })

        try FileManager.default.removeItem(at: file)
        #expect(await wait { sink.all.contains { $0.path == "dir/n.txt" && $0.file == .absent } })
    }

    @Test func gitPathsAndExcludedFilesAreNeverReported() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        let sink = Collector()
        let watcher = make(root, exclusions: Exclusions(extraPatterns: ["*.secret"]), sink)
        try watcher.start()
        defer { watcher.stop() }
        try Data("x".utf8).write(to: root.appendingPathComponent(".git/HEAD"))
        try Data("x".utf8).write(to: root.appendingPathComponent(".git/objects/ab"))
        try Data("K=1".utf8).write(to: root.appendingPathComponent(".env"))
        try Data("x".utf8).write(to: root.appendingPathComponent("db.secret"))
        try Data("x".utf8).write(to: root.appendingPathComponent("id_rsa"))
        try Data("ok".utf8).write(to: root.appendingPathComponent("visible.txt"))
        #expect(await wait { sink.paths().contains("visible.txt") })
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(sink.paths() == ["visible.txt"], "got \(sink.paths())")
        #expect(watcher.isIgnored(".git/config"))
        #expect(watcher.isIgnored("a/.GIT/config"))
        #expect(watcher.isIgnored("sub/.env"))
        #expect(!watcher.isIgnored("src/.gitignore"))
    }

    @Test func aSymlinkInTheShareIsNotReportedAndItsTargetIsNotRead() async throws {
        let root = try folder()
        let outside = try folder()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        let sink = Collector()
        let watcher = make(root, sink)
        try watcher.start()
        defer { watcher.stop() }
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link.txt").path,
            withDestinationPath: outside.appendingPathComponent("secret.txt").path)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("dirlink").path,
            withDestinationPath: outside.path)
        try Data("ok".utf8).write(to: root.appendingPathComponent("ok.txt"))
        #expect(await wait { sink.paths().contains("ok.txt") })
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(sink.paths() == ["ok.txt"], "got \(sink.paths())")
        // A change outside the share, behind the folder link, is not seen either.
        try Data("changed".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(sink.paths() == ["ok.txt"])
    }

    @Test func aFileRemovedBeforeItIsReadIsReportedAbsentNotAnError() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let sink = Collector()
        let watcher = make(root, debounce: 0.2, sink)
        watcher.submit(relative: "vanished.txt", hints: .removed)
        #expect(await wait { sink.all.count == 1 })
        #expect(sink.all.first?.file == .absent)
        #expect(sink.all.first?.hints == .removed)
        watcher.stop()
    }

    @Test func pathsThatLeaveTheShareAreDroppedAtTheReader() async throws {
        let root = try folder()
        let outside = try folder()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try Data("secret".utf8).write(to: outside.appendingPathComponent("s.txt"))
        let sink = Collector()
        let watcher = make(root, debounce: 0.1, sink)
        watcher.submit(relative: "../" + outside.lastPathComponent + "/s.txt", hints: [])
        watcher.submit(relative: "/etc/passwd", hints: [])
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(sink.all.isEmpty)
        #expect(watcher.relativePath(of: outside.path + "/s.txt") == nil)
        #expect(watcher.relativePath(of: root.path + "-evil/x") == nil)
        #expect(watcher.relativePath(of: root.path + "/a/../../x") == nil)
        watcher.stop()
    }

    @Test func aRescanFindsChangedAndDeletedFilesByHash() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("keep".utf8).write(to: root.appendingPathComponent("same.txt"))
        try Data("old".utf8).write(to: root.appendingPathComponent("edit.txt"))
        try Data("bye".utf8).write(to: root.appendingPathComponent("del.txt"))
        let sink = Collector()
        let watcher = make(root, debounce: 0.1, sink)
        try watcher.start()
        defer { watcher.stop() }
        // Teach the watcher the three files through explicit notes.
        for name in ["same.txt", "edit.txt", "del.txt"] {
            watcher.submit(relative: name, hints: [])
        }
        #expect(await wait { sink.all.count >= 3 })
        try await Task.sleep(nanoseconds: 400_000_000)
        let before = sink.all.count
        watcher.rescan()
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(sink.all.count == before, "a rescan of unchanged files reports nothing")

        try Data("new".utf8).write(to: root.appendingPathComponent("edit.txt"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("del.txt"))
        watcher.rescan()
        #expect(
            await wait {
                let tail = Array(sink.all.dropFirst(before))
                return tail.contains { $0.path == "edit.txt" }
                    && tail.contains { $0.path == "del.txt" && $0.file == .absent }
            })
        #expect(!Array(sink.all.dropFirst(before)).contains { $0.path == "same.txt" })
    }

    @Test func theWatcherLeavesNoTraceInTheFolder() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("ref".utf8).write(to: root.appendingPathComponent(".git/HEAD"))
        try Data("a".utf8).write(to: root.appendingPathComponent("a.txt"))
        let before = listing(root)
        let sink = Collector()
        let watcher = make(root, sink)
        try watcher.start()
        watcher.rescan()
        watcher.submit(relative: "a.txt", hints: [])
        #expect(await wait { sink.paths().contains("a.txt") })
        watcher.stop()
        #expect(listing(root) == before)
    }

    @Test func afterStopNothingIsReported() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let sink = Collector()
        let watcher = make(root, debounce: 0.3, sink)
        try watcher.start()
        try Data("x".utf8).write(to: root.appendingPathComponent("late.txt"))
        watcher.submit(relative: "late.txt", hints: [])
        watcher.stop()
        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(sink.all.isEmpty)
    }
}
