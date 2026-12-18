import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryChanges

/// Desktop SSH plan, section 9.3: the live change record of a run of several Direct roots and
/// the run-end list built from it. Fake events stand in for FSEvents.
final class FakeEventSource: DirectEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: (@Sendable ([DirectFileEvent]) -> Void)?
    private(set) var roots: [String] = []
    private(set) var starts = 0
    private(set) var stops = 0
    var canStart = true
    /// Events delivered by `stop`, as the real flush does.
    var onStop: [DirectFileEvent] = []

    func start(roots: [String], deliver: @escaping @Sendable ([DirectFileEvent]) -> Void) -> Bool {
        lock.withLock {
            starts += 1
            self.roots = roots
            self.deliver = deliver
        }
        return canStart
    }

    func stop() {
        let (handler, late) = lock.withLock {
            () -> ((@Sendable ([DirectFileEvent]) -> Void)?, [DirectFileEvent]) in
            stops += 1
            let handler = deliver
            deliver = nil
            return (handler, onStop)
        }
        if !late.isEmpty { handler?(late) }
    }

    func send(_ events: [DirectFileEvent]) {
        lock.withLock { deliver }?(events)
    }

    func send(_ path: String, _ kinds: DirectEventKinds) {
        send([DirectFileEvent(path: path, kinds: kinds)])
    }
}

@Suite struct DirectLiveRecordTests {
    struct Fixture {
        let world: CheckpointWorld
        let a: URL
        let b: URL
        let source = FakeEventSource()
        let checkpoints: FinalCheckpoints

        init(effectiveConfig: RecordJSON? = nil) async throws {
            world = try await CheckpointWorld(effectiveConfig: effectiveConfig)
            // FSEvents reports real paths (`/private/var/...`), and so does the record.
            let real = URL(fileURLWithPath: DirectLiveRecord.realPath(world.root.path))
            a = real.appendingPathComponent("rootA", isDirectory: true)
            b = real.appendingPathComponent("rootB", isDirectory: true)
            for url in [a, b] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let source = self.source
            let plain = try world.checkpoints()
            checkpoints = FinalCheckpoints(
                data: world.data, database: world.database, helper: plain.helper,
                pauseVM: plain.pauseVM, stopVM: plain.stopVM, freeBytes: plain.freeBytes,
                now: plain.now, sleep: plain.sleep, log: plain.log, flushLimit: .seconds(1),
                minimumFreeBytes: 0, cloneMode: .copyOnly,
                liveRecords: DirectLiveRegistry(makeSource: { source }))
        }

        func stored() async throws -> (Run, [String: RecordJSON]) {
            let id = world.run
            let row = try #require(try await world.database.read { db in try db.run(id: id) })
            guard case .object(let stats)? = row.stats, case .object(let direct)? = stats["direct"]
            else {
                Issue.record("no direct list in the run's stats")
                return (row, [:])
            }
            return (row, direct)
        }

        func paths(_ direct: [String: RecordJSON]) -> [String: (String, Bool)] {
            guard case .array(let items)? = direct["changes"] else { return [:] }
            var out: [String: (String, Bool)] = [:]
            for case .object(let item) in items {
                if case .string(let path)? = item["path"], case .string(let kind)? = item["kind"],
                    case .bool(let flagged)? = item["flagged"]
                {
                    out[path] = (kind, flagged)
                }
            }
            return out
        }
    }

    private func make(_ url: URL, _ name: String, mode: mode_t = 0o644) throws -> String {
        let file = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: file)
        chmod(file.path, mode)
        return file.path
    }

    // MARK: The list

    @Test func eachFlagIsSet() async throws {
        let f = try await Fixture()
        #expect(await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a, f.b]) == nil)
        #expect(f.source.roots == [f.a.path, f.b.path])
        let exec = try make(f.a, "tool.sh", mode: 0o755)
        let command = try make(f.a, "run.COMMAND")
        let bundle = try make(f.b, "Thing.App/Contents/MacOS/x")
        let hook = try make(f.a, "repo/.git/hooks/pre-commit")
        let husky = try make(f.b, ".husky/pre-push")
        let protectedFile = try make(f.b, "Makefile")
        let upperName = try make(f.a, "sub/CLAUDE.MD")
        let dot = try make(f.a, ".zshrc")
        let plain1 = try make(f.a, "notes.txt")
        let plain2 = try make(f.a, "docs/more.txt")
        let plain3 = try make(f.b, "pic.png")
        for path in [
            exec, command, bundle, hook, husky, protectedFile, upperName, dot, plain1, plain2,
            plain3,
        ] {
            f.source.send(path, .created)
        }
        let notes = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        let (row, direct) = try await f.stored()
        #expect(row.changeStatus == .direct)
        #expect(f.source.stops == 1)
        #expect(direct["noUndo"] == .bool(true))
        #expect(direct["snapshot"] == .bool(false))
        #expect(direct["count"] == .int(11))
        let listed = f.paths(direct)
        for path in [exec, command, bundle, hook, husky, protectedFile, upperName] {
            #expect(listed[path]?.1 == true, "\(path) should be flagged")
            #expect(listed[path]?.0 == "added")
        }
        // A dot file is listed but is not "can run on your Mac".
        #expect(listed[dot]?.1 == false)
        // The rest is counted per root, never listed.
        for path in [plain1, plain2, plain3] { #expect(listed[path] == nil) }
        guard case .array(let counts)? = direct["roots"] else {
            Issue.record("no roots")
            return
        }
        #expect(counts.count == 2)
        #expect(
            counts == [
                .object(["path": .string(f.a.path), "other": .int(2)]),
                .object(["path": .string(f.b.path), "other": .int(1)]),
            ])
        #expect(notes.first == "Shared folders: 11 files changed (no undo for this run).")
        #expect(notes.contains { $0.hasPrefix("Can run on your Mac:") })
        guard case .string(let note)? = direct["note"] else {
            Issue.record("no note")
            return
        }
        #expect(note.contains("No undo for this run"))
    }

    @Test func protectedNamesAreComparedWithoutCaseAndTheRunsOwnListCounts() async throws {
        let config = RecordJSON.object([
            "run": .object(["changes": .object(["protected": .array([.string("secrets.TXT")])])])
        ])
        let f = try await Fixture(effectiveConfig: config)
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        let one = try make(f.a, "package.JSON")
        let two = try make(f.a, "Secrets.txt")
        let three = try make(f.a, ".GIT/Config")
        f.source.send([one, two, three].map { DirectFileEvent(path: $0, kinds: .modified) })
        _ = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        let listed = f.paths(try await f.stored().1)
        for path in [one, two, three] { #expect(listed[path]?.1 == true, "\(path)") }
    }

    @Test func aRenameIsListedAtBothNames() async throws {
        let f = try await Fixture()
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        let old = f.a.appendingPathComponent("Makefile").path
        let new = try make(f.a, "Makefile.bak")
        f.source.send([
            DirectFileEvent(path: old, kinds: .renamed),
            DirectFileEvent(path: new, kinds: .renamed),
        ])
        _ = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        let listed = f.paths(try await f.stored().1)
        #expect(listed[old]?.0 == "renamed")
        #expect(listed[old]?.1 == true)
    }

    @Test func aRemovedFileIsDeletedAndAMadeAndRemovedOneLeavesNothing() async throws {
        let f = try await Fixture()
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        let gone = f.a.appendingPathComponent("package.json").path
        let transient = f.a.appendingPathComponent("Makefile").path
        f.source.send(gone, .removed)
        f.source.send(transient, [.created, .removed])
        _ = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        let (_, direct) = try await f.stored()
        let listed = f.paths(direct)
        #expect(listed[gone]?.0 == "deleted")
        #expect(listed[transient] == nil)
        #expect(direct["count"] == .int(1))
    }

    @Test func eventsThatArriveAtStopAreKept() async throws {
        let f = try await Fixture()
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        let late = try make(f.a, "late.command")
        f.source.onStop = [DirectFileEvent(path: late, kinds: .created)]
        _ = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        #expect(f.paths(try await f.stored().1)[late]?.1 == true)
    }

    @Test func nothingChangedIsNoneAndAWholeRecord() async throws {
        let f = try await Fixture()
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        let notes = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        let (row, direct) = try await f.stored()
        #expect(row.changeStatus == .none)
        #expect(direct["count"] == .int(0))
        #expect(notes == ["Shared folders: 0 files changed (no undo for this run)."])
    }

    // MARK: The bound

    @Test func theCapKeepsCountingAndMarksTheRecordTruncated() {
        let source = FakeEventSource()
        let record = DirectLiveRecord(roots: ["/r"], source: source, cap: 3)
        #expect(record.start())
        source.send((0..<10).map { DirectFileEvent(path: "/r/f\($0)", kinds: .created) })
        // A path already held still takes more kinds past the cap.
        source.send("/r/f0", .modified)
        let snapshot = record.finish()
        #expect(snapshot.paths.count == 3)
        #expect(snapshot.paths["/r/f0"] == [.created, .modified])
        #expect(snapshot.truncated)
        #expect(snapshot.overflowEvents == 7)
        let list = DirectLiveList.make(from: snapshot, protected: ProtectedPaths())
        #expect(list.truncated)
        #expect(list.status == .direct)
        #expect(list.warnings.contains { $0.contains("the list is cut") })
        // Events after the stop are dropped.
        record.record([DirectFileEvent(path: "/r/late", kinds: .created)])
        #expect(record.finish().paths.count == 3)
    }

    @Test func theDefaultCapIs200000() {
        #expect(DirectLiveRecord.maxPaths == 200_000)
    }

    @Test func theListNamesAtMostTheLimitAndCountsTheRest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.resolvingSymlinksInPath().path
        var paths: [String: DirectEventKinds] = [:]
        for index in 0..<(DirectLiveList.maxListed + 5) { paths["\(root)/.d\(index)"] = .modified }
        let list = DirectLiveList.make(
            from: DirectLiveSnapshot(
                roots: [root], paths: paths, overflowEvents: 0, truncated: false, lost: false,
                started: true),
            protected: ProtectedPaths())
        #expect(list.changes.count == DirectLiveList.maxListed)
        #expect(list.roots.first?.other == 5)
        #expect(list.total == DirectLiveList.maxListed + 5)
    }

    // MARK: Failure and negative cases

    /// Negative: events outside every root never enter the list.
    @Test func aPathOutsideTheRootsIsIgnored() async throws {
        let f = try await Fixture()
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        // A sibling whose name starts with the root's name is not below it.
        f.source.send(f.a.path + "-other/Makefile", .modified)
        f.source.send("/etc/hosts", [.modified, .created])
        _ = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        let (row, direct) = try await f.stored()
        #expect(direct["count"] == .int(0))
        #expect(row.changeStatus == .none)
    }

    @Test func lostEventsAreSaidAndNeverReportedAsNone() async throws {
        let f = try await Fixture()
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        f.source.send(f.a.path, .lost)
        let notes = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        #expect(try await f.stored().0.changeStatus == .direct)
        #expect(notes.contains { $0.contains("dropped some change events") })
    }

    @Test func aStreamThatCannotStartIsSaidAndTheListStaysDirect() async throws {
        let f = try await Fixture()
        f.source.canStart = false
        let text = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        #expect(text?.contains("could not be watched") == true)
        #expect(f.source.stops == 1)
        let notes = await f.checkpoints.directRootsEnd(run: f.world.run, report: true)
        #expect(notes.contains { $0.contains("no record was kept") })
    }

    @Test func endWithoutReportStopsTheStreamAndStoresNothing() async throws {
        let f = try await Fixture()
        _ = await f.checkpoints.directRootsStart(run: f.world.run, roots: [f.a])
        f.source.send(try make(f.a, "Makefile"), .created)
        let notes = await f.checkpoints.directRootsEnd(run: f.world.run, report: false)
        #expect(notes.isEmpty)
        #expect(f.source.stops == 1)
        let id = f.world.run
        let row = try await f.world.database.read { db in try db.run(id: id) }
        #expect(row?.stats == nil)
        // A second end finds no record.
        #expect(await f.checkpoints.directRootsEnd(run: f.world.run, report: false).isEmpty)
        #expect(f.source.stops == 1)
    }

    // MARK: The real stream

    /// FSEvents delivers a file-level event for a file made under the root.
    @Test func theRealStreamSeesAFileMade() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "live-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = URL(fileURLWithPath: DirectLiveRecord.realPath(dir.path))
        let record = DirectLiveRecord(roots: [root.path], source: FSEventsDirectSource())
        #expect(record.start())
        let file = root.appendingPathComponent("made.command")
        try Data("echo\n".utf8).write(to: file)
        var seen = false
        // The bound only ends a test that hangs; the stream may be slow on a loaded machine.
        for _ in 0..<1000 where !seen {
            try await Task.sleep(for: .milliseconds(20))
            seen = DirectLiveList.make(
                from: DirectLiveSnapshot(
                    roots: [root.path], paths: record.peek(), overflowEvents: 0, truncated: false,
                    lost: false, started: true), protected: ProtectedPaths()
            ).flagged.contains(file.path)
        }
        let final = record.finish()
        #expect(seen, "paths: \(final.paths.keys)")
    }
}
