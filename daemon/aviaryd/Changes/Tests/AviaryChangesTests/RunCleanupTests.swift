import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryChanges

/// Rulings E88 to E92 at the service: the clean-up of a run once its Changes are final.
@Suite struct RunCleanupTests {
    // MARK: Positive

    /// After an apply that decides the set, the working copy goes, the saved copies keep only
    /// the row paths, each row's diff still works and `cleanedAt` and the size are stored.
    @Test func anApplyCleansTheRun() async throws {
        let f = try await ServiceFixture(helper: true)
        let row = f.modified("src/a.txt")
        f.put("src/other.txt", "same\n", in: f.checkpoint)
        f.put("src/other.txt", "same\n", in: f.baseline)
        f.put("deep/x/y.txt", "y\n", in: f.checkpoint)
        f.put("src/a.txt", "agent\n", in: f.workspace)
        f.put("big.bin", "data\n", in: f.workspace)
        f.put("leftover", "s\n", in: f.data.staging(f.run).path)
        let set = try await f.changeSet([row])
        _ = try await f.service.apply(
            ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["src/a.txt"]))
        await f.service.cleanupsSettled()

        #expect(!f.exists(f.workspace))
        #expect(!f.exists(f.runPath(".cleanup-workspace")))
        #expect(!f.exists(f.data.staging(f.run).path))
        #expect(f.exists(f.checkpoint + "/src/a.txt"))
        #expect(!f.exists(f.checkpoint + "/src/other.txt"))
        #expect(!f.exists(f.checkpoint + "/deep"))
        #expect(f.exists(f.baseline + "/src/a.txt"))
        #expect(!f.exists(f.baseline + "/src/other.txt"))
        let stored = try await f.storedRun()
        #expect(stored?.cleanedAt != nil)
        #expect(stored?.diskMeasuredAt != nil)
        if ServiceFixture.helperBuilt {
            let diff = try await f.service.fileDiff(
                FileDiffRequest(runId: f.run.rawValue, path: "src/a.txt"))
            #expect(diff.hunks.flatMap(\.lines).contains(DiffLine(op: .added, text: "agent\n")))
        }
    }

    /// After Undo of a cleaned run, the same rows apply again from the trimmed checkpoint.
    @Test func anApplyAfterUndoWorksOnACleanedRun() async throws {
        let f = try await ServiceFixture()
        let row = f.modified("src/a.txt")
        f.put("other.txt", "x\n", in: f.checkpoint)
        let set = try await f.changeSet([row])
        let run = f.run.rawValue
        let first = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: ["src/a.txt"]))
        await f.service.cleanupsSettled()
        #expect(try await f.storedRun()?.cleanedAt != nil)
        #expect(!f.exists(f.checkpoint + "/other.txt"))
        _ = try await f.service.undo(ApplyRef(runId: run, applyId: first.applyId))
        #expect(f.read("src/a.txt") == "base\n")
        let again = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: ["src/a.txt"]))
        #expect(again.status == .applied)
        #expect(f.read("src/a.txt") == "agent\n")
    }

    /// A discard that decides the set cleans the run up.
    @Test func aDiscardCleansTheRun() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("x"), f.modified("y")])
        f.put("x", "new\n", in: f.workspace)
        _ = try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: set))
        await f.service.cleanupsSettled()
        #expect(!f.exists(f.workspace))
        #expect(try await f.storedRun()?.cleanedAt != nil)
        #expect(f.exists(f.checkpoint + "/x"))
    }

    /// The end of a run with an empty change set cleans and measures it (ruling E92).
    @Test func aRunThatEndsWithAnEmptySetIsCleaned() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("file", "w\n", in: f.workspace)
        f.put("file", "w\n", in: f.checkpoint)
        _ = await f.service.runEnded(run: f.run)
        #expect(!f.exists(f.workspace))
        #expect(!f.exists(f.checkpoint + "/file"))
        #expect(f.exists(f.checkpoint))
        let stored = try await f.storedRun()
        #expect(stored?.cleanedAt != nil)
        #expect(stored?.diskMeasuredAt != nil)
    }

    /// Ruling E89: an undecided run is never cleaned, at the end or by the start sweep.
    @Test func anUndecidedRunIsUntouched() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([f.added("x")])
        f.put("x", "new\n", in: f.workspace)
        f.put("extra", "e\n", in: f.checkpoint)
        #expect(try await f.service.cleanUp(f.run) == .notReady)
        _ = await f.service.runEnded(run: f.run)
        _ = await f.service.startCleanup()
        #expect(f.exists(f.workspace + "/x"))
        #expect(f.exists(f.checkpoint + "/extra"))
        #expect(try await f.storedRun()?.cleanedAt == nil)
    }

    /// Ruling E88: a run with no change set keeps its checkpoint whole.
    @Test func aRunWithNoChangeSetIsUntouched() async throws {
        let f = try await ServiceFixture()
        f.put("x", "new\n", in: f.workspace)
        f.put("x", "new\n", in: f.checkpoint)
        #expect(try await f.service.cleanUp(f.run) == .notReady)
        _ = await f.service.startCleanup()
        #expect(f.exists(f.workspace + "/x"))
        #expect(f.exists(f.checkpoint + "/x"))
        #expect(try await f.storedRun()?.cleanedAt == nil)
    }

    /// Ruling E91: a clean-up cut short (the workspace renamed, the trim not done, no
    /// `cleanedAt`) is finished by the start sweep. The sweep removes `.cleanup-workspace` of
    /// any run, and leaves the `workspace` of a run that is not ready.
    @Test func theStartSweepFinishesACleanupCutShort() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("old", "o\n", in: f.runPath(".cleanup-workspace"))
        f.put("extra", "e\n", in: f.checkpoint)
        let other = try await f.otherRun()
        try await f.changeSet([f.added("z")], run: other)
        f.put("kept", "k\n", in: f.data.workspace(other).path)
        f.put("old", "o\n", in: f.data.runFolder(other).path + "/.cleanup-workspace")

        _ = await f.service.startCleanup()
        await f.service.cleanupsSettled()
        #expect(!f.exists(f.runPath(".cleanup-workspace")))
        #expect(!f.exists(f.checkpoint + "/extra"))
        #expect(try await f.storedRun()?.cleanedAt != nil)
        #expect(!f.exists(f.data.runFolder(other).path + "/.cleanup-workspace"))
        #expect(f.exists(f.data.workspace(other).path + "/kept"))
    }

    /// A key another write holds queues the clean-up; the release runs it.
    @Test func aBusyKeyQueuesTheCleanup() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("w", "w\n", in: f.workspace)
        let (_, project) = try await f.service.loadRun(f.run)
        let key = ChangeService.rootKey(project, run: f.run)
        try await f.service.claim(key)
        #expect(try await f.service.cleanUp(f.run) == .queued)
        #expect(f.exists(f.workspace + "/w"))
        #expect(try await f.storedRun()?.cleanedAt == nil)
        await f.service.release(key)
        await f.service.cleanupsSettled()
        #expect(!f.exists(f.workspace))
        #expect(try await f.storedRun()?.cleanedAt != nil)
    }

    // MARK: Negative (security)

    /// Security negative test: a link in `workspace`, `checkpoints` or `baseline` that points
    /// outside the run is unlinked and its target is not changed.
    @Test func linksOutsideAreUnlinkedNotFollowed() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        let outside = f.root + "/outside"
        f.put("secret", "keep me\n", in: outside)
        f.put("inner/deep", "deep\n", in: outside)
        for side in [f.workspace, f.checkpoint, f.baseline] {
            try FileManager.default.createDirectory(
                atPath: side, withIntermediateDirectories: true)
            #expect(symlink(outside, side + "/dirlink") == 0)
            #expect(symlink(outside + "/secret", side + "/filelink") == 0)
        }
        let before = try f.snapshot(outside)
        #expect(try await f.service.cleanUp(f.run) == .cleaned)
        for side in [f.checkpoint, f.baseline] {
            #expect(!f.lexists(side + "/dirlink"))
            #expect(!f.lexists(side + "/filelink"))
        }
        #expect(!f.lexists(f.workspace))
        #expect(try f.snapshot(outside) == before)
    }

    /// Security negative test: a link where a kept parent folder should be is not entered.
    @Test func aLinkAtAKeptParentIsNotEntered() async throws {
        let f = try await ServiceFixture()
        let outside = f.root + "/outside"
        f.put("dir/a.txt", "theirs\n", in: outside)
        f.put("dir/b.txt", "theirs\n", in: outside)
        try FileManager.default.createDirectory(
            atPath: f.checkpoint, withIntermediateDirectories: true)
        #expect(symlink(outside + "/dir", f.checkpoint + "/dir") == 0)
        var row = Change(changesetId: "", path: "dir/a.txt", kind: .added, mode: 0o644)
        row.decision = .discarded
        try await f.changeSet([row])
        let before = try f.snapshot(outside)
        #expect(try await f.service.cleanUp(f.run) == .cleaned)
        #expect(try f.snapshot(outside) == before)
    }

    /// Security negative test: a row path with `..`, `.` or an absolute path refuses the whole
    /// clean-up before any file goes. (A NUL is covered by `FolderTrimTests`.)
    @Test func aHostileRowPathIsRefused() async throws {
        for hostile in ["../escape", "a/../../escape", "/etc/hosts", "./x", "/base64:Li4vZQ=="] {
            let f = try await ServiceFixture()
            f.put("w", "w\n", in: f.workspace)
            f.put("extra", "e\n", in: f.checkpoint)
            var row = Change(changesetId: "", path: hostile, kind: .added, mode: 0o644)
            row.decision = .discarded
            try await f.changeSet([row])
            await expectAviary(.invalidState) { try await f.service.cleanUp(f.run) }
            #expect(f.exists(f.workspace + "/w"), "\(hostile)")
            #expect(f.exists(f.checkpoint + "/extra"), "\(hostile)")
            #expect(try await f.storedRun()?.cleanedAt == nil)
        }
    }

    /// Security negative test: a hostile path in the run's file history refuses the clean-up.
    @Test func aHostileHistoryPathIsRefused() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("w", "w\n", in: f.workspace)
        let run = f.run.rawValue
        try await f.database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO file_versions (runId, path, seq, ts, op, hash, size, stored)
                    VALUES (?, '../../x', 1, 1, 'modified', NULL, 0, 0)
                    """, arguments: [run])
        }
        await expectAviary(.invalidState) { try await f.service.cleanUp(f.run) }
        #expect(f.exists(f.workspace + "/w"))
    }

    /// Security negative test: a run that is not over is refused.
    @Test func aRunningRunIsRefused() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("w", "w\n", in: f.workspace)
        let run = f.run
        try await f.database.write {
            try $0.execute(
                sql: "UPDATE runs SET state = 'running' WHERE id = ?", arguments: [run.rawValue])
        }
        await expectAviary(.invalidState) { try await f.service.cleanUp(run) }
        _ = await f.service.startCleanup()
        #expect(f.exists(f.workspace + "/w"))
        #expect(try await f.storedRun()?.cleanedAt == nil)
    }

    /// Security negative test: an interrupted apply refuses the clean-up.
    @Test func anInterruptedApplyIsRefused() async throws {
        let stop = Mutex(true)
        let faults = ApplyFaults(stop: { step in step == .beforeEnd && stop.withLock { $0 } })
        let f = try await ServiceFixture(faults: faults)
        let row = f.added("x")
        f.put("x", "new\n", in: f.workspace)
        let set = try await f.changeSet([row])
        await expectAviary(.internal) {
            try await f.service.apply(
                ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["x"]))
        }
        // Mark the row decided, so only the interrupted apply stands in the way.
        try await f.database.write { db in
            try db.execute(
                sql: "UPDATE changes SET decision = 'discarded' WHERE changesetId = ?",
                arguments: [set])
            try db.execute(
                sql: "UPDATE changesets SET decidedAt = 5 WHERE id = ?", arguments: [set])
        }
        await f.service.cleanupsSettled()
        await expectAviary(.invalidState) { try await f.service.cleanUp(f.run) }
        #expect(f.exists(f.workspace + "/x"))
        #expect(try await f.storedRun()?.cleanedAt == nil)
    }

    /// Security negative test: a run a delete holds is neither cleaned nor measured, also when
    /// it ends (ruling E91).
    @Test func aRunBeingDeletedIsNeitherCleanedNorMeasured() async throws {
        let f = try await ServiceFixture()
        try await f.changeSet([])
        f.put("w", "w\n", in: f.workspace)
        let run = f.run
        let service = f.service
        let gate = StepGate()
        await service.setDeleteHold { gate.hold() }
        let delete = Task { try await service.deleteRun(DeleteRunRequest(runId: run.rawValue)) }
        await gate.waitEntered()
        await expectAviary(.invalidState) { try await service.cleanUp(run) }
        _ = await service.runEnded(run: run)
        #expect(f.exists(f.workspace + "/w"))
        let stored = try await f.storedRun()
        #expect(stored?.cleanedAt == nil)
        #expect(stored?.diskMeasuredAt == nil)
        gate.open()
        _ = try await delete.value
    }

    /// Security negative test: the project folder is byte for byte the same after a clean-up.
    @Test func theProjectFolderIsNotTouched() async throws {
        let f = try await ServiceFixture()
        let row = f.modified("src/a.txt")
        f.put("README", "hello\n", in: f.project)
        try await f.changeSet([row])
        f.put("src/a.txt", "agent\n", in: f.workspace)
        let before = try f.snapshot(f.project)
        try await f.database.write { db in
            try db.execute(sql: "UPDATE changes SET decision = 'discarded'")
            try db.execute(sql: "UPDATE changesets SET decidedAt = 5")
        }
        #expect(try await f.service.cleanUp(f.run) == .cleaned)
        #expect(try f.snapshot(f.project) == before)
    }

    /// Security negative test: a non-canonical id never names a folder.
    @Test func aHostileIdIsNotFound() async throws {
        let f = try await ServiceFixture()
        let lower = RunID(rawValue: f.run.rawValue.lowercased())
        if let lower, lower.rawValue != f.run.rawValue {
            await expectAviary(.notFound) { try await f.service.cleanUp(lower) }
        }
    }
}

extension ServiceFixture {
    var workspace: String { data.workspace(run).path }

    func runPath(_ name: String) -> String { data.runFolder(run).path + "/" + name }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    func lexists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func storedRun() async throws -> Run? {
        let run = self.run
        return try await database.read { try $0.run(id: run) }
    }

    /// Every entry below `folder`: its kind, mode and content.
    func snapshot(_ folder: String) throws -> [String: String] {
        var out: [String: String] = [:]
        let items = FileManager.default.enumerator(atPath: folder)
        while let name = items?.nextObject() as? String {
            let path = folder + "/" + name
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            let content = FileManager.default.contents(atPath: path).map {
                String(decoding: $0, as: UTF8.self)
            }
            out[name] = "\(info.st_mode) \(info.st_size) \(content ?? "-")"
        }
        return out
    }
}
