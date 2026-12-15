import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Spec 9.12: the start snapshot and the run-end list of a Direct mount run.
@Suite struct DirectEndTests {
    private func project(_ world: CheckpointWorld) throws -> URL {
        let url = world.root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try world.write("a.txt", in: url, "one\n")
        try world.write(".git/config", in: url, "[core]\n")
        try world.write(".git/hooks/pre-commit", in: url, "#!/bin/sh\n")
        return url
    }

    /// The baseline folder of the fixture is made empty by the world; a snapshot needs it gone.
    private func freshRun(
        _ world: CheckpointWorld
    ) throws {
        try FileManager.default.removeItem(at: world.data.baseline(world.run))
    }

    private func stored(_ world: CheckpointWorld) async throws -> Run {
        let id = world.run
        let row = try await world.database.read { db in try db.run(id: id) }
        return try #require(row)
    }

    @Test func snapshotIsClonedAndRecorded() async throws {
        let world = try await CheckpointWorld()
        let root = try project(world)
        try freshRun(world)
        let outside = world.root.appendingPathComponent("outside", isDirectory: true)
        try world.write("secret.txt", in: outside, "outside\n")
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link"), withDestinationURL: outside)
        let note = try await world.checkpoints().directSnapshot(
            run: world.run, projectRoot: root, limit: DirectSnapshot.defaultLimit)
        #expect(note == nil)
        let baseline = world.data.baseline(world.run)
        #expect(
            try String(contentsOf: baseline.appendingPathComponent("a.txt"), encoding: .utf8)
                == "one\n")
        // A link is cloned as a link; what it points at is not copied.
        var info = stat()
        #expect(lstat(baseline.appendingPathComponent("link").path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFLNK)
        #expect(try await stored(world).snapshotTaken)
    }

    @Test func snapshotSwitchedOffTakesNoSnapshot() async throws {
        let off = RecordJSON.object([
            "run": .object(["filesystem": .object(["direct": .object(["snapshot": .bool(false)])])])
        ])
        let world = try await CheckpointWorld(effectiveConfig: off)
        let root = try project(world)
        try freshRun(world)
        let note = try await world.checkpoints().directSnapshot(
            run: world.run, projectRoot: root, limit: DirectSnapshot.defaultLimit)
        #expect(note == nil)
        #expect(!FileManager.default.fileExists(atPath: world.data.baseline(world.run).path))
        #expect(try await !stored(world).snapshotTaken)
    }

    @Test func snapshotSkippedAboveTheLimit() async throws {
        let world = try await CheckpointWorld()
        let root = try project(world)
        try freshRun(world)
        let note = try await world.checkpoints().directSnapshot(
            run: world.run, projectRoot: root, limit: 3)
        #expect(note?.contains("larger than") == true)
        #expect(!FileManager.default.fileExists(atPath: world.data.baseline(world.run).path))
        #expect(try await !stored(world).snapshotTaken)
    }

    @Test func snapshotSkippedOnAnotherVolumeOrWithoutClone() async throws {
        let world = try await CheckpointWorld()
        let root = try project(world)
        let destination = world.data.baseline(world.run).deletingLastPathComponent()
            .appendingPathComponent("b2")
        var calls = DirectSnapshot.Calls()
        calls.device = { path in path.hasSuffix("/project") ? 1 : 2 }
        let volume = DirectSnapshot.take(
            project: root.path, destination: destination, dataRoot: world.data.root,
            limit: DirectSnapshot.defaultLimit, calls: calls)
        #expect(volume == .skipped("the data folder is on another volume than the project"))
        var noClone = DirectSnapshot.Calls()
        noClone.clone = { _, _ in ENOTSUP }
        let result = DirectSnapshot.take(
            project: root.path, destination: destination, dataRoot: world.data.root,
            limit: DirectSnapshot.defaultLimit, calls: noClone)
        #expect(result == .skipped("the volume cannot clone files"))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func measureStopsAtTheLimitAndSkipsLinks() async throws {
        let world = try await CheckpointWorld()
        let root = try project(world)
        let big = world.root.appendingPathComponent("big", isDirectory: true)
        try world.write("huge.bin", in: big, String(repeating: "x", count: 1000))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link"), withDestinationURL: big)
        #expect(DirectSnapshot.measure(root.path, limit: 1 << 20) < 1000)
        #expect(DirectSnapshot.measure(big.path, limit: 10) > 10)
    }

    @Test func endListsChangesAndFlagsRunnableOnes() async throws {
        let world = try await CheckpointWorld()
        let root = try project(world)
        try freshRun(world)
        let helper = try world.fakeHelper(
            Wire.printf(Wire.added("Makefile")) + "\n" + Wire.printf(Wire.added("src/new.txt"))
                + "\n" + Wire.printf(Wire.summary(added: 2)))
        let checkpoints = try world.checkpoints(helper: helper)
        _ = await checkpoints.directSnapshot(
            run: world.run, projectRoot: root, limit: DirectSnapshot.defaultLimit)
        // After the snapshot the agent adds a hook, edits the git config and removes nothing.
        try world.write(".git/hooks/post-commit", in: root, "#!/bin/sh\n")
        try world.write(".git/config", in: root, "[core]\n\tfilemode = false\n")
        try FileManager.default.removeItem(at: root.appendingPathComponent(".git/hooks/pre-commit"))
        let notes = await checkpoints.directEnd(run: world.run, projectRoot: root)
        let row = try await stored(world)
        #expect(row.changeStatus == .direct)
        guard case .object(let members)? = row.stats, case .object(let direct)? = members["direct"]
        else {
            Issue.record("no direct list in the run's stats")
            return
        }
        #expect(direct["count"] == .int(5))
        #expect(notes.first == "Direct mount: 5 files changed since the start snapshot.")
        let flagged = notes.last ?? ""
        for path in [
            "Makefile", ".git/hooks/post-commit", ".git/hooks/pre-commit", ".git/config",
        ] {
            #expect(flagged.contains(path), "\(path) should be flagged: \(flagged)")
        }
        #expect(!flagged.contains("src/new.txt"))
    }

    @Test func endWithNothingChangedIsNone() async throws {
        let world = try await CheckpointWorld()
        let root = try project(world)
        try freshRun(world)
        let helper = try world.fakeHelper(Wire.printf(Wire.summary(added: 0)))
        let checkpoints = try world.checkpoints(helper: helper)
        _ = await checkpoints.directSnapshot(
            run: world.run, projectRoot: root, limit: DirectSnapshot.defaultLimit)
        let notes = await checkpoints.directEnd(run: world.run, projectRoot: root)
        #expect(try await stored(world).changeStatus == .none)
        #expect(notes == ["Direct mount: 0 files changed since the start snapshot."])
    }

    @Test func endWithoutASnapshotSaysSoAndStaysDirect() async throws {
        let world = try await CheckpointWorld()
        let root = try project(world)
        let notes = try await world.checkpoints().directEnd(run: world.run, projectRoot: root)
        #expect(notes == ["No start snapshot: the changed files are not listed"])
        #expect(try await stored(world).changeStatus == .direct)
    }

    @Test func gitCompareListsAddedChangedDeletedAndFollowsNoLink() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gitcmp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let base = tmp.appendingPathComponent("base")
        let head = tmp.appendingPathComponent("head")
        let fm = FileManager.default
        for dir in [base, head] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(".git/hooks"), withIntermediateDirectories: true)
        }
        try "a".write(
            to: base.appendingPathComponent(".git/hooks/gone"), atomically: true, encoding: .utf8)
        try "a".write(
            to: base.appendingPathComponent(".git/hooks/same"), atomically: true, encoding: .utf8)
        try "a".write(
            to: head.appendingPathComponent(".git/hooks/same"), atomically: true, encoding: .utf8)
        try fm.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
            ofItemAtPath: base.appendingPathComponent(".git/hooks/same").path)
        try fm.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
            ofItemAtPath: head.appendingPathComponent(".git/hooks/same").path)
        try "bb".write(
            to: head.appendingPathComponent(".git/hooks/new"), atomically: true, encoding: .utf8)
        // A link as a hook is listed as itself, and what it points at is not read.
        try fm.createSymbolicLink(
            at: head.appendingPathComponent(".git/hooks/link"), withDestinationURL: tmp)
        let found = GitSensitiveCompare.changes(base: base.path, head: head.path)
        #expect(
            found.map { "\($0.kind) \($0.path)" } == [
                "deleted .git/hooks/gone", "added .git/hooks/link", "added .git/hooks/new",
            ])
    }
}
