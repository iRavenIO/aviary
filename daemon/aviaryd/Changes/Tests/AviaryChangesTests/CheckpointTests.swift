import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// The final checkpoint of a run (rulings H2, H3, H4, H24, H31) on a temporary data folder,
/// with fake VM calls and a fake av-diff. No test boots a VM.
@Suite struct CheckpointTests {
    // MARK: The happy path

    @Test func flushThenPauseThenCloneThenChangeSet() async throws {
        let world = try await CheckpointWorld()
        try world.write("src/a.txt", in: world.workspace, "hello")
        let checkpoints = try world.checkpoints()

        let notes = await world.capture(checkpoints)

        #expect(notes.isEmpty)
        #expect(world.steps.withLock { $0 } == ["send flush", "pause"])
        let copy = try String(
            contentsOf: world.checkpoint.appendingPathComponent("src/a.txt"), encoding: .utf8)
        #expect(copy == "hello")
        let row = try #require(try await world.row())
        #expect(row.complete)
        #expect(row.trigger == .runEnd)
        #expect(row.path == world.checkpoint.path)
        #expect(!CheckpointWorld.exists(world.partial))

        #expect(await checkpoints.makeChangeSet(run: world.run).isEmpty)
        let sets = try await world.changeSets()
        #expect(sets.count == 1)
        #expect(sets.first?.incomplete == false)
        #expect(try await world.runRow()?.changeStatus == .pending)
        let summary = try #require(try await world.summary())
        #expect(summary.changeSet == sets.first?.id)
        #expect(summary.incomplete.isEmpty)
    }

    /// H31: the run record and the log keep how long each step took.
    @Test func stepTimingsAreRecorded() async throws {
        let world = try await CheckpointWorld()
        let checkpoints = try world.checkpoints()
        _ = await world.capture(checkpoints)
        _ = await checkpoints.makeChangeSet(run: world.run)
        let summary = try #require(try await world.summary())
        #expect(Set(summary.timings.keys) == ["flush", "pause", "clone", "diff"])
        let lines = world.logLines.withLock { $0 }
        #expect(lines.contains { $0.contains("checkpoint flush") && $0.contains("clone") })
        #expect(lines.contains { $0.contains(": diff ") && $0.hasSuffix(" ms") })
    }

    @Test func aStopMakesAStopCheckpoint() async throws {
        let world = try await CheckpointWorld()
        _ = await world.capture(try world.checkpoints(), stopped: true)
        #expect(try await world.row()?.trigger == .stop)
    }

    @Test func anEmptyChangeSetSetsTheStatusToNone() async throws {
        let world = try await CheckpointWorld()
        let checkpoints = try world.checkpoints(
            helper: try world.fakeHelper(Wire.printf(Wire.summary())))
        _ = await world.capture(checkpoints)
        _ = await checkpoints.makeChangeSet(run: world.run)
        #expect(try await world.runRow()?.changeStatus == RunChangeStatus.none)
    }

    // MARK: Incomplete checkpoints (H4)

    @Test func noAnswerInFiveSecondsIsIncomplete() async throws {
        let world = try await CheckpointWorld()
        let clock = ManualClock()
        let checkpoints = try world.checkpoints(sleep: clock.sleep)
        let task = Task { await world.capture(checkpoints, answer: { _ in [] }) }
        try await clock.waitForSleep()
        #expect(clock.requested == [.seconds(5)])
        clock.fire()
        let notes = await task.value
        #expect(world.steps.withLock { $0 } == ["send flush", "pause"])
        let row = try #require(try await world.row())
        #expect(!row.complete)
        #expect(notes.first?.contains("did not answer flush within 5 seconds") == true)
        _ = await checkpoints.makeChangeSet(run: world.run)
        #expect(try await world.changeSets().first?.incomplete == true)
    }

    @Test func aRefusalIsIncomplete() async throws {
        let world = try await CheckpointWorld()
        _ = await world.capture(
            try world.checkpoints(), answer: { _ in [.status(GuestStatus(state: "refused"))] })
        #expect(try await world.row()?.complete == false)
        #expect(try await world.summary()?.incomplete == ["The guest refused flush."])
    }

    @Test func aProtocolOneGuestIsIncompleteAndGetsNoFlush() async throws {
        let world = try await CheckpointWorld()
        _ = await world.capture(try world.checkpoints(), protocolNumber: 1)
        #expect(world.sent.withLock { $0 }.isEmpty)
        #expect(world.steps.withLock { $0 } == ["pause"])
        #expect(try await world.row()?.complete == false)
    }

    /// Negative test: a forged answer does not make the checkpoint complete.
    @Test func aWrongTokenIsIncomplete() async throws {
        let world = try await CheckpointWorld()
        let clock = ManualClock()
        let checkpoints = try world.checkpoints(sleep: clock.sleep)
        let task = Task {
            await world.capture(
                checkpoints,
                answer: { _ in [.flushed(Flushed(token: "forged", frozen: 1, synced: true))] })
        }
        try await clock.waitForSleep()
        clock.fire()
        _ = await task.value
        #expect(try await world.row()?.complete == false)
        #expect(world.logLines.withLock { $0 }.contains { $0.contains("another token") })
    }

    @Test func aVMThatStoppedFirstIsClonedWithoutFlushOrPause() async throws {
        let world = try await CheckpointWorld()
        try world.write("a.txt", in: world.workspace, "x")
        _ = await world.capture(try world.checkpoints(), vmStopped: true)
        #expect(world.steps.withLock { $0 }.isEmpty)
        #expect(world.sent.withLock { $0 }.isEmpty)
        let row = try #require(try await world.row())
        #expect(!row.complete)
        #expect(CheckpointWorld.exists(world.checkpoint.appendingPathComponent("a.txt")))
    }

    @Test func aPauseFailureStopsTheVMAndStillClones() async throws {
        let world = try await CheckpointWorld()
        world.pauseError = AviaryError(.internal, message: "pause failed")
        _ = await world.capture(try world.checkpoints())
        #expect(world.steps.withLock { $0 } == ["send flush", "pause", "stop"])
        #expect(try await world.row()?.complete == false)
    }

    @Test func aVMGoneAtTheStopStillClones() async throws {
        let world = try await CheckpointWorld()
        world.pauseError = AviaryError(.internal, message: "pause failed")
        world.stopError = AviaryError(.notFound, message: "gone")
        _ = await world.capture(try world.checkpoints())
        #expect(try await world.row()?.complete == false)
    }

    /// Negative test: a VM that can be neither paused nor stopped may still write, so no
    /// clone is taken and the run records why.
    @Test func aVMThatCannotBePausedOrStoppedGetsNoChangeSet() async throws {
        let world = try await CheckpointWorld()
        world.pauseError = AviaryError(.internal, message: "pause failed")
        world.stopError = AviaryError(.internal, message: "stop failed")
        let notes = await world.capture(try world.checkpoints())
        #expect(try await world.row() == nil)
        #expect(!CheckpointWorld.exists(world.checkpoint))
        #expect(try await world.summary()?.noChangeSet?.contains("neither be paused") == true)
        #expect(notes.first?.hasPrefix("No change set was made") == true)
    }

    /// ADR 0007: below 2 GB free, no clone.
    @Test func tooLittleDiskGetsNoChangeSet() async throws {
        let world = try await CheckpointWorld()
        world.free = (2 << 30) - 1
        _ = await world.capture(try world.checkpoints())
        #expect(try await world.row() == nil)
        #expect(!CheckpointWorld.exists(world.checkpoint))
        #expect(try await world.summary()?.noChangeSet?.contains("Too little free disk") == true)
        #expect(try await world.checkpoints().makeChangeSet(run: world.run).isEmpty)
        #expect(try await world.changeSets().isEmpty)
    }

    @Test func aCloneErrorGetsNoChangeSetAndLeavesNoPartialFolder() async throws {
        let world = try await CheckpointWorld()
        try FileManager.default.removeItem(at: world.workspace)
        let notes = await world.capture(try world.checkpoints())
        #expect(try await world.row() == nil)
        #expect(!CheckpointWorld.exists(world.partial))
        #expect(notes.first?.contains("could not be cloned") == true)
    }

    @Test func aGatewayCauseMakesItIncomplete() async throws {
        let world = try await CheckpointWorld()
        _ = await world.capture(try world.checkpoints(), cause: "The gateway stopped.")
        #expect(try await world.summary()?.incomplete == ["The gateway stopped."])
    }

    // MARK: Untrusted workspace (MC-8)

    /// Negative test: a workspace that the guest replaced with a link to a host folder is not
    /// followed; nothing of the link's target reaches the checkpoint.
    @Test func aWorkspaceThatIsALinkIsNotFollowed() async throws {
        let world = try await CheckpointWorld()
        let secret = world.root.appendingPathComponent("host-secret", isDirectory: true)
        try world.write("key.txt", in: secret, "secret")
        try FileManager.default.removeItem(at: world.workspace)
        try FileManager.default.createSymbolicLink(at: world.workspace, withDestinationURL: secret)
        _ = await world.capture(try world.checkpoints())
        #expect(!CheckpointWorld.exists(world.checkpoint.appendingPathComponent("key.txt")))
        #expect(try await world.row() == nil)
    }

    /// Negative test: a link inside the workspace is copied as a link, not followed.
    @Test func aLinkInsideTheWorkspaceStaysALink() async throws {
        let world = try await CheckpointWorld()
        let secret = world.root.appendingPathComponent("host-secret.txt")
        try "secret".write(to: secret, atomically: false, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: world.workspace.appendingPathComponent("link"), withDestinationURL: secret)
        _ = await world.capture(try world.checkpoints())
        var st = stat()
        #expect(lstat(world.checkpoint.appendingPathComponent("link").path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFLNK)
    }

    /// FS-2: the checkpoint and its diff never change the baseline, the project's copy.
    @Test func fs2TheBaselineStaysUnchanged() async throws {
        let world = try await CheckpointWorld()
        let baseline = world.data.baseline(world.run)
        try world.write("a.txt", in: baseline, "base")
        try world.write("a.txt", in: world.workspace, "head")
        let before = try Data(contentsOf: baseline.appendingPathComponent("a.txt"))
        let checkpoints = try world.checkpoints()
        _ = await world.capture(checkpoints)
        _ = await checkpoints.makeChangeSet(run: world.run)
        let after = try Data(contentsOf: baseline.appendingPathComponent("a.txt"))
        #expect(before == after)
        let names = try FileManager.default.contentsOfDirectory(atPath: baseline.path)
        #expect(names == ["a.txt"])
    }

    // MARK: Diff failure (H24)

    @Test func aDiffFailureKeepsTheCheckpointAndRecordsIt() async throws {
        let world = try await CheckpointWorld()
        let checkpoints = try world.checkpoints(helper: try world.fakeHelper("exit 3"))
        _ = await world.capture(checkpoints)
        let notes = await checkpoints.makeChangeSet(run: world.run)
        #expect(notes.first?.hasPrefix("The changes could not be listed") == true)
        #expect(try await world.changeSets().isEmpty)
        #expect(try await world.row() != nil)
        #expect(CheckpointWorld.exists(world.checkpoint))
        #expect(try await world.summary()?.diffFailure != nil)
    }

    @Test func aSecondMakeChangeSetDoesNothing() async throws {
        let world = try await CheckpointWorld()
        let checkpoints = try world.checkpoints()
        _ = await world.capture(checkpoints)
        _ = await checkpoints.makeChangeSet(run: world.run)
        _ = await checkpoints.makeChangeSet(run: world.run)
        #expect(try await world.changeSets().count == 1)
    }

    @Test func otherStatsMembersAreKept() async throws {
        let world = try await CheckpointWorld()
        let id = world.run
        try await world.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET stats = ? WHERE id = ?",
                arguments: [#"{"failureReason":"x"}"#, id.rawValue])
        }
        _ = await world.capture(try world.checkpoints())
        let stats = try await world.runRow()?.stats
        guard case .object(let members)? = stats else {
            Issue.record("No stats.")
            return
        }
        #expect(members["failureReason"] == .string("x"))
        #expect(members["checkpoint"] != nil)
    }

    // MARK: Restart at each step (H4, H24)

    /// The daemon died during the clone: the half-made folder goes, and the clone is taken
    /// again from the run's moved workspace.
    @Test func restartDuringTheCloneRemovesThePartialAndClonesAgain() async throws {
        let world = try await CheckpointWorld()
        try world.write("half.txt", in: world.partial, "half")
        let moved = world.data.runFolder(world.run).appendingPathComponent("workspace")
        try world.write("a.txt", in: moved, "moved")
        let notes = try await world.checkpoints().recover(run: world.run)
        #expect(!CheckpointWorld.exists(world.partial))
        #expect(!CheckpointWorld.exists(world.checkpoint.appendingPathComponent("half.txt")))
        #expect(CheckpointWorld.exists(world.checkpoint.appendingPathComponent("a.txt")))
        let row = try #require(try await world.row())
        #expect(!row.complete)
        #expect(try await world.changeSets().first?.incomplete == true)
        #expect(notes.contains { $0.contains("The daemon restarted during the run.") })
    }

    /// The daemon died before any checkpoint (during flush or pause): same as above.
    @Test func restartBeforeTheCheckpointClonesTheMovedWorkspace() async throws {
        let world = try await CheckpointWorld()
        let moved = world.data.runFolder(world.run).appendingPathComponent("workspace")
        try world.write("a.txt", in: moved, "moved")
        _ = try await world.checkpoints().recover(run: world.run)
        #expect(try await world.row()?.complete == false)
        #expect(try await world.changeSets().count == 1)
    }

    /// The daemon died after the rename but before the record: the whole clone is kept and
    /// gets a record, marked incomplete.
    @Test func restartAfterTheCloneBeforeItsRecordKeepsTheClone() async throws {
        let world = try await CheckpointWorld()
        try world.write("a.txt", in: world.checkpoint, "whole")
        _ = try await world.checkpoints().recover(run: world.run)
        #expect(try await world.row()?.complete == false)
        #expect(
            try String(
                contentsOf: world.checkpoint.appendingPathComponent("a.txt"), encoding: .utf8)
                == "whole")
        #expect(try await world.changeSets().count == 1)
    }

    /// The daemon died after the checkpoint, before the diff: the diff runs again, and the
    /// checkpoint keeps its own completeness.
    @Test func restartBeforeTheDiffRunsTheDiff() async throws {
        let world = try await CheckpointWorld()
        let checkpoints = try world.checkpoints()
        _ = await world.capture(checkpoints)
        #expect(try await world.changeSets().isEmpty)
        _ = await checkpoints.recover(run: world.run)
        #expect(try await world.row()?.complete == true)
        #expect(try await world.changeSets().first?.incomplete == false)
    }

    /// The daemon died after the change set: nothing more happens.
    @Test func restartAfterTheChangeSetDoesNothing() async throws {
        let world = try await CheckpointWorld()
        let checkpoints = try world.checkpoints()
        _ = await world.capture(checkpoints)
        _ = await checkpoints.makeChangeSet(run: world.run)
        #expect(await checkpoints.recover(run: world.run).isEmpty)
        #expect(try await world.changeSets().count == 1)
    }

    /// A restart with nothing to clone records that there is no change set, and does not crash.
    @Test func restartWithNoWorkspaceRecordsNoChangeSet() async throws {
        let world = try await CheckpointWorld()
        let notes = try await world.checkpoints().recover(run: world.run)
        #expect(try await world.row() == nil)
        #expect(notes.first?.hasPrefix("No change set was made") == true)
    }

    /// Negative test: on restart, a run folder's workspace that is a link is not followed.
    @Test func restartDoesNotFollowAWorkspaceLink() async throws {
        let world = try await CheckpointWorld()
        let secret = world.root.appendingPathComponent("host-secret", isDirectory: true)
        try world.write("key.txt", in: secret, "secret")
        try FileManager.default.createSymbolicLink(
            at: world.data.runFolder(world.run).appendingPathComponent("workspace"),
            withDestinationURL: secret)
        _ = try await world.checkpoints().recover(run: world.run)
        #expect(!CheckpointWorld.exists(world.checkpoint.appendingPathComponent("key.txt")))
    }

    // MARK: Settings

    @Test func runSettingsComeFromTheStoredConfig() {
        let config = RecordJSON.object([
            "run": .object([
                "security": .object(["exclude": .array([.string("*.key")])]),
                "filesystem": .object(["vmLocal": .array([.string("node_modules")])]),
                "changes": .object(["protected": .array([.string("Makefile")])]),
            ])
        ])
        let settings = CheckpointRunSettings(effectiveConfig: config)
        #expect(settings.exclude == ["*.key"])
        #expect(settings.vmLocal == ["node_modules"])
        #expect(settings.protected == ["Makefile"])
        #expect(CheckpointRunSettings(effectiveConfig: nil) == CheckpointRunSettings())
    }

    @Test func summaryRoundTrips() {
        var summary = CheckpointSummary()
        summary.incomplete = ["a"]
        summary.noChangeSet = "b"
        summary.diffFailure = "c"
        summary.changeSet = "d"
        summary.timings = ["flush": 3]
        summary.entries = 4
        #expect(CheckpointSummary(json: summary.json) == summary)
    }
}
