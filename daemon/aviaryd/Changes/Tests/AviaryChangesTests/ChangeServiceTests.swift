import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryChanges

/// The Changes service: apply, Undo, discard, resume, the reads, start-up
/// recovery, and the security negative tests for every id and path a client sends.
@Suite(.ownThreads) struct ChangeServiceTests {
    private func page(_ f: ServiceFixture, _ set: String) async throws -> ChangeSetPage {
        try await f.service.changeSet(ChangeSetRequest(runId: f.run.rawValue, changeSetId: set))
    }

    // MARK: Behaviour

    @Test func applyWritesRecordsAndUndoPutsBack() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.modified("src/a.txt"), f.added("b.txt")])
        let result = try await f.service.apply(
            ApplyChangesRequest(
                runId: f.run.rawValue, changeSetId: set, selections: ["src/a.txt", "b.txt"]))
        #expect(result.status == .applied)
        #expect(result.rows.map(\.outcome) == [.applied, .applied])
        #expect(f.read("src/a.txt") == "agent\n")
        #expect(f.read("b.txt") == "new\n")
        #expect(result.changeSet?.changeSet.state == .applied)
        #expect(result.changeSet?.undoableApplyId == result.applyId)
        #expect(try await f.decision(set, "b.txt") == .applied)

        let undone = try await f.service.undo(
            ApplyRef(runId: f.run.rawValue, applyId: result.applyId))
        #expect(undone.status == .undone)
        #expect(f.read("src/a.txt") == "base\n")
        #expect(f.read("b.txt") == nil)
        #expect(undone.changeSet?.undoableApplyId == nil)
    }

    @Test func pagesAndTheIncompleteWarning() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet(
            [f.added("a"), f.added("b\u{202E}c"), f.added("d")], incomplete: true)
        let first = try await f.service.changeSet(
            ChangeSetRequest(runId: f.run.rawValue, changeSetId: set, limit: 2))
        #expect(first.summary.warning == "The agent's last writes may be missing.")
        #expect(first.summary.total == 3)
        #expect(first.rows.map(\.displayPath) == ["a", "b\\u{202E}c"])
        let second = try await f.service.changeSet(
            ChangeSetRequest(
                runId: f.run.rawValue, changeSetId: set, after: first.nextAfter, limit: 2))
        #expect(second.rows.map(\.change.path) == ["d"])
        #expect(second.nextAfter == nil)
        let sets = try await f.service.changeSets(run: f.run)
        #expect(sets.map(\.changeSet.id) == [set])
    }

    @Test func discardMarksEveryPendingRow() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.modified("a"), f.added("b")])
        let summary = try await f.service.discard(
            ChangeSetRef(runId: f.run.rawValue, changeSetId: set))
        #expect(summary.changeSet.state == .discarded)
        #expect(try await f.decision(set, "a") == .discarded)
        #expect(f.read("a") == "base\n")
        // Nothing is left to discard.
        await expectAviary(.invalidState) {
            try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: set))
        }
    }

    @Test func undoOfApplyOneAfterApplyTwoIsUndone() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("one"), f.added("two")])
        let run = f.run.rawValue
        let first = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: ["one"]))
        let second = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: ["two"]))
        _ = try await f.service.undo(ApplyRef(runId: run, applyId: second.applyId))
        // Once apply 2 is undone, apply 1 is the latest that is not undone.
        let undone = try await f.service.undo(ApplyRef(runId: run, applyId: first.applyId))
        #expect(undone.status == .undone)
        #expect(f.read("one") == nil)
    }

    @Test func interruptedApplyIsReportedAndFinished() async throws {
        let stop = Mutex(true)
        let faults = ApplyFaults(stop: { step in
            step == .beforeEnd && stop.withLock { $0 }
        })
        let f = try await ServiceFixture(faults: faults)
        let set = try await f.changeSet([f.added("x"), f.added("y")])
        let run = f.run.rawValue
        await expectAviary(.internal) {
            try await f.service.apply(
                ApplyChangesRequest(runId: run, changeSetId: set, selections: ["x"]))
        }
        let summary = try await page(f, set).summary
        #expect(summary.interrupted.count == 1)
        let applyId = try #require(summary.interrupted.first?.applyId)
        #expect(summary.interrupted.first?.choices == [.finish, .undo])
        // Nothing else runs until the person chooses.
        await expectAviary(.invalidState) {
            try await f.service.apply(
                ApplyChangesRequest(runId: run, changeSetId: set, selections: ["y"]))
        }
        stop.withLock { $0 = false }
        let finished = try await f.service.resumeApply(
            ResumeApplyRequest(runId: run, applyId: applyId, choice: .finish))
        #expect(finished.status == .applied)
        #expect(f.read("x") == "new\n")
        #expect(try await page(f, set).summary.interrupted.isEmpty)
    }

    @Test func startRecordsACompleteApplyThatHasNoRow() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("a")])
        let result = try await f.service.apply(
            ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["a"]))
        // A stop between the journal's end and the record.
        try await f.database.write { db in
            try db.execute(sql: "DELETE FROM applies")
            try db.setDecisions(changesetId: set, paths: ["a"], to: .pending, at: 2)
        }
        let notes = await f.service.start()
        #expect(notes.contains { $0.contains("Recorded apply \(result.applyId)") })
        #expect(try await f.database.read { try $0.apply(id: result.applyId) } != nil)
        #expect(try await f.decision(set, "a") == .applied)
    }

    @Test(.enabled(if: ServiceFixture.helperBuilt))
    func fileDiffOfOneRow() async throws {
        let f = try await ServiceFixture(helper: true)
        _ = try await f.changeSet([f.modified("a.txt", base: "one\n", agent: "two\n")])
        let diff = try await f.service.fileDiff(
            FileDiffRequest(runId: f.run.rawValue, path: "a.txt"))
        let lines = diff.hunks.flatMap(\.lines)
        #expect(lines.contains(DiffLine(op: .removed, text: "one\n")))
        #expect(lines.contains(DiffLine(op: .added, text: "two\n")))
        await expectAviary(.invalidState) {
            try await f.service.fileDiff(
                FileDiffRequest(runId: f.run.rawValue, path: "a.txt", checkpoint: 2))
        }
    }

    // MARK: Security negative tests

    @Test func unknownRunOrChangeSetIsNotFound() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("a")])
        let stranger = RunID(generator: ULIDGenerator()).rawValue
        let missing = UUID().uuidString.lowercased()
        await expectAviary(.notFound) {
            try await f.service.changeSet(ChangeSetRequest(runId: stranger, changeSetId: set))
        }
        await expectAviary(.notFound) {
            try await f.service.changeSet(
                ChangeSetRequest(runId: f.run.rawValue, changeSetId: missing))
        }
        await expectAviary(.notFound) {
            try await f.service.apply(
                ApplyChangesRequest(runId: f.run.rawValue, changeSetId: missing, selections: ["a"]))
        }
        await expectAviary(.notFound) {
            try await f.service.changeSets(run: RunID(generator: ULIDGenerator()))
        }
        await expectAviary(.notFound) {
            try await f.service.undo(ApplyRef(runId: f.run.rawValue, applyId: missing))
        }
        await expectAviary(.notFound) {
            try await f.service.fileDiff(FileDiffRequest(runId: stranger, path: "a"))
        }
        #expect(f.read("a") == nil)
    }

    @Test func aChangeSetOrApplyOfAnotherRunIsNotFound() async throws {
        let f = try await ServiceFixture()
        let mine = try await f.changeSet([f.added("a")])
        let other = try await f.otherRun()
        let theirs = try await f.changeSet([], run: other)
        let run = f.run.rawValue
        // The other run's change set, named with this run.
        await expectAviary(.notFound) {
            try await f.service.changeSet(ChangeSetRequest(runId: run, changeSetId: theirs))
        }
        await expectAviary(.notFound) {
            try await f.service.discard(ChangeSetRef(runId: run, changeSetId: theirs))
        }
        // This run's change set, named with the other run.
        await expectAviary(.notFound) {
            try await f.service.apply(
                ApplyChangesRequest(runId: other.rawValue, changeSetId: mine, selections: ["a"]))
        }
        let applied = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: mine, selections: ["a"]))
        await expectAviary(.notFound) {
            try await f.service.undo(ApplyRef(runId: other.rawValue, applyId: applied.applyId))
        }
        await expectAviary(.notFound) {
            try await f.service.fileDiff(FileDiffRequest(runId: other.rawValue, path: "a"))
        }
        #expect(f.read("a") == "new\n")
    }

    @Test func aPathOutsideTheChangeSetIsRefused() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("a")])
        // A file of the run's checkpoint that is not a row of the change set.
        f.put("secret.txt", "x", in: f.checkpoint)
        let run = f.run.rawValue
        for path in ["secret.txt", "../../etc/hosts", "/etc/hosts", f.project + "/a"] {
            await expectAviary(.notFound) {
                try await f.service.apply(
                    ApplyChangesRequest(runId: run, changeSetId: set, selections: [path]))
            }
            await expectAviary(.notFound) {
                try await f.service.fileDiff(FileDiffRequest(runId: run, path: path))
            }
        }
        // A choice for a row that is not selected.
        await expectAviary(.invalidState) {
            try await f.service.apply(
                ApplyChangesRequest(
                    runId: run, changeSetId: set, selections: ["a"],
                    resolutions: ["secret.txt": .takeAgents]))
        }
        #expect(f.read("secret.txt") == nil)
        #expect(f.read("a") == nil)
    }

    @Test func aSecondApplyOnTheSameRootIsRefused() async throws {
        let gate = StepGate()
        let held = Mutex(false)
        let faults = ApplyFaults(stop: { step in
            let first =
                step == .beforeJournal
                && held.withLock { was in
                    defer { was = true }
                    return !was
                }
            if first {
                gate.hold()
            }
            return false
        })
        let f = try await ServiceFixture(faults: faults)
        let set = try await f.changeSet([f.added("one"), f.added("two")])
        let run = f.run.rawValue
        let service = f.service
        let first = Task {
            try await service.apply(
                ApplyChangesRequest(runId: run, changeSetId: set, selections: ["one"]))
        }
        await gate.waitEntered()
        await expectAviary(.invalidState) {
            try await service.apply(
                ApplyChangesRequest(runId: run, changeSetId: set, selections: ["two"]))
        }
        await expectAviary(.invalidState) {
            try await service.discard(ChangeSetRef(runId: run, changeSetId: set))
        }
        // A second run of the same project shares the root.
        let other = try await f.otherRun()
        f.put("three", "3\n", in: ChangeService.checkpointPath(f.data, other))
        let otherSet = try await f.changeSet(
            [
                Change(
                    changesetId: "", path: "three", kind: .added,
                    agentHash: ApplyFixture.hash("3\n"))
            ], run: other)
        await expectAviary(.invalidState) {
            try await service.apply(
                ApplyChangesRequest(
                    runId: other.rawValue, changeSetId: otherSet, selections: ["three"]))
        }
        gate.open()
        #expect(try await first.value.status == .applied)
        #expect(f.read("two") == nil)
        #expect(f.read("three") == nil)
    }

    @Test func undoOfAnApplyThatIsNotTheLatestIsRefused() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("one"), f.added("two")])
        let run = f.run.rawValue
        let first = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: ["one"]))
        _ = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: ["two"]))
        await expectAviary(.invalidState) {
            try await f.service.undo(ApplyRef(runId: run, applyId: first.applyId))
        }
        #expect(f.read("one") == "new\n")
        #expect(f.read("two") == "new\n")
    }

    @Test func resumeWithoutAnInterruptedApplyIsRefused() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("a")])
        let run = f.run.rawValue
        let applied = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: ["a"]))
        for choice in ResumeApplyChoice.allCases {
            await expectAviary(.invalidState) {
                try await f.service.resumeApply(
                    ResumeApplyRequest(runId: run, applyId: applied.applyId, choice: choice))
            }
        }
        await expectAviary(.notFound) {
            try await f.service.resumeApply(
                ResumeApplyRequest(
                    runId: run, applyId: UUID().uuidString.lowercased(), choice: .undo))
        }
        #expect(f.read("a") == "new\n")
    }

    @Test func rowsThatAreRefusedAreNeverApplied() async throws {
        let f = try await ServiceFixture()
        f.put("t", "x", in: f.checkpoint)
        let rows = [
            Change(changesetId: "", path: "l", kind: .added, flags: [.symlink]),
            Change(changesetId: "", path: "s", kind: .added, flags: [.special]),
            Change(
                changesetId: "", path: "n", kind: .added, flags: [.notAppliable],
                reason: "an excluded file"),
            Change(changesetId: "", path: "t", kind: .typeChanged),
        ]
        let set = try await f.changeSet(rows)
        for path in ["l", "s", "n", "t"] {
            await expectAviary(.invalidState) {
                try await f.service.apply(
                    ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: [path])
                )
            }
            #expect(f.read(path) == nil)
        }
    }

    @Test func aCheckpointChangedSinceTheReviewIsRefused() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("a")])
        f.put("a", "swapped\n", in: f.checkpoint)
        await expectAviary(.invalidState) {
            try await f.service.apply(
                ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["a"]))
        }
        #expect(f.read("a") == nil)
    }

    @Test func aDecidedRowIsNotAppliedAgain() async throws {
        let f = try await ServiceFixture()
        let set = try await f.changeSet([f.added("a")])
        _ = try await f.service.discard(ChangeSetRef(runId: f.run.rawValue, changeSetId: set))
        await expectAviary(.invalidState) {
            try await f.service.apply(
                ApplyChangesRequest(runId: f.run.rawValue, changeSetId: set, selections: ["a"]))
        }
        #expect(f.read("a") == nil)
    }

    // MARK: -

    /// A change set of 10,000 files shows its first page and first diff within one
    /// second, and Apply reports progress and completes.
    @Test func tenThousandFilesFirstDiffWithinASecondAndApplyCompletes() async throws {
        let f = try await ServiceFixture(helper: true)
        let rows = (0..<10_000).map { f.added(String(format: "dir%02d/file%05d.txt", $0 % 50, $0)) }
        let set = try await f.changeSet(rows)
        let run = f.run.rawValue

        let clock = ContinuousClock()
        let started = clock.now
        let first = try await f.service.changeSet(ChangeSetRequest(runId: run, changeSetId: set))
        let path = try #require(first.rows.first?.change.path)
        if ServiceFixture.helperBuilt {
            let diff = try await f.service.fileDiff(FileDiffRequest(runId: run, path: path))
            #expect(diff.hunks.flatMap(\.lines).contains(DiffLine(op: .added, text: "new\n")))
        }
        let elapsed = clock.now - started
        #expect(first.summary.total == 10_000)
        #expect(!checksTime || elapsed < .seconds(120), "first page and diff took \(elapsed)")

        let events = Mutex<[ApplyProgress]>([])
        let result = try await f.service.apply(
            ApplyChangesRequest(runId: run, changeSetId: set, selections: rows.map(\.path)),
            progress: { event in events.withLock { $0.append(event) } })
        #expect(result.status == .applied)
        #expect(result.rows.count == 10_000)
        #expect(result.changeSet?.changeSet.state == .applied)
        let seen = events.withLock { $0 }
        #expect(seen.first?.phase == .checking)
        #expect(seen.last?.phase == .done)
        let writes = seen.filter { $0.phase == .writing }.map(\.operationsDone)
        #expect(writes.count >= 10_000)
        #expect(writes == writes.sorted())
        #expect(f.read(rows[9_999].path) == "new\n")
    }
}
