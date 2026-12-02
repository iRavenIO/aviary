import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// The fixes of review B of wave B (`m4-review-b.md`): B-1, B-2, B-3, B-5, B-6 and B-13 (a).
@Suite struct ApplyReviewBTests {
    typealias F = PlanFixture

    private static func modifiedPair(_ fx: ApplyFixture) -> [String: String] {
        fx.put("a.txt", "a-base")
        fx.put("b.txt", "b-base")
        let before = fx.tree
        fx.modified("a.txt", base: "a-base", agent: "a-agent")
        fx.modified("b.txt", base: "b-base", agent: "b-agent")
        return before
    }

    // MARK: B-1

    /// Security negative test (B-1): a rollback whose reversal fails, for a reason other than
    /// a change by someone else, is not closed as rolled back. The journal stays interrupted,
    /// so recovery offers Undo again and the person's version comes back from `pre/`.
    @Test func rollbackWithAFailedReversalStaysInterrupted() throws {
        let fx = try ApplyFixture()
        let before = Self.modifiedPair(fx)
        var faults = ApplyFaults(safeFS: FaultPoint { _, path in path == "b.txt" ? EIO : nil })
        faults.undoSafeFS = FaultPoint { _, _ in ENOSPC }
        let report = try ApplyEngine.apply(
            fx.request(), at: fx.location(), faults: faults, now: applyNow)
        guard case .rolledBack = report.status else {
            Issue.record("expected a rollback, got \(report.status)")
            return
        }
        #expect(fx.read("a.txt") == "a-agent", "the reversal of a.txt was made to fail")
        #expect(report.undoPending)
        #expect(report.store == nil)
        let folder = fx.location().applyFolder
        #expect(ApplyEngine.state(of: folder) == .interrupted)
        #expect(ApplyEngine.interruptedApplies(in: URL(fileURLWithPath: fx.applies)) == [folder])

        let undo = try ApplyEngine.resumeApply(at: fx.location(), choice: .undo, now: applyNow)
        #expect(!undo.undoPending)
        #expect(fx.tree == before)
        #expect(ApplyEngine.state(of: folder) == .rolledBack)
    }

    /// B-1 for recovery's Undo: a failed reversal leaves the journal interrupted.
    @Test func recoveryUndoWithAFailedReversalStaysInterrupted() throws {
        let fx = try ApplyFixture()
        let before = Self.modifiedPair(fx)
        #expect(throws: ApplyError.stopped(.beforeEnd)) {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: .stop(at: .beforeEnd), now: applyNow)
        }
        let after = fx.tree
        let folder = fx.location().applyFolder
        let failed = try ApplyEngine.resumeApply(
            at: fx.location(), choice: .undo,
            faults: ApplyFaults(undoSafeFS: FaultPoint { _, _ in EIO }), now: applyNow)
        #expect(failed.undoPending)
        #expect(fx.tree == after)
        #expect(ApplyEngine.state(of: folder) == .interrupted)

        let undo = try ApplyEngine.resumeApply(at: fx.location(), choice: .undo, now: applyNow)
        #expect(!undo.undoPending)
        #expect(fx.tree == before)
        #expect(ApplyEngine.state(of: folder) == .rolledBack)
    }

    /// A reversal refused because the person changed the file is not a failure: the rollback
    /// closes and the file is listed (H22, AI-11).
    @Test func aChangedFileStillClosesTheRollback() throws {
        let fx = try ApplyFixture()
        _ = Self.modifiedPair(fx)
        let project = fx.project
        let faults = ApplyFaults(
            safeFS: FaultPoint { _, path in
                guard path == "b.txt" else { return nil }
                FileManager.default.createFile(
                    atPath: project + "/a.txt", contents: Data("person".utf8))
                return EIO
            })
        let report = try ApplyEngine.apply(
            fx.request(), at: fx.location(), faults: faults, now: applyNow)
        #expect(!report.undoPending)
        #expect(report.kept.map(\.path) == ["a.txt"])
        #expect(fx.read("a.txt") == "person")
        #expect(ApplyEngine.state(of: fx.location().applyFolder) == .rolledBack)
    }

    // MARK: B-2

    /// B-2: a complete journal without an `applies` row gives the update the apply returned.
    @Test func aCompleteJournalWithoutARowIsRebuilt() throws {
        let fx = try ApplyFixture()
        _ = fx.mixed()
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        let stored = try #require(report.store)
        let applies = URL(fileURLWithPath: fx.applies)

        let found = ApplyEngine.unrecordedApplies(in: applies, isRecorded: { _ in false })
        #expect(found.map(\.folder) == [fx.location().applyFolder])
        #expect(try found.first?.update.get() == stored)
        #expect(ApplyEngine.unrecordedApplies(in: applies, isRecorded: { $0 == "ap1" }).isEmpty)
    }

    /// B-2 after a Finish that met a file changed by someone else: that row is left out, as
    /// Finish left it out. `a.txt` was written but not marked before the crash.
    @Test func aFinishedJournalIsRebuiltWithoutTheForeignRow() throws {
        let fx = try ApplyFixture()
        _ = Self.modifiedPair(fx)
        #expect(throws: ApplyError.stopped(.afterOperation(0))) {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: .stop(at: .afterOperation(0)),
                now: applyNow)
        }
        #expect(fx.read("a.txt") == "a-agent")
        let applies = URL(fileURLWithPath: fx.applies)
        #expect(ApplyEngine.unrecordedApplies(in: applies, isRecorded: { _ in false }).isEmpty)
        fx.put("b.txt", "person")
        let finish = try ApplyEngine.resumeApply(
            at: fx.location(), choice: .finish, now: applyNow + 9)
        let stored = try #require(finish.store)
        #expect(stored.decisions["a.txt"] == .applied)
        #expect(stored.decisions["b.txt"] == nil)
        let found = ApplyEngine.unrecordedApplies(in: applies, isRecorded: { _ in false })
        #expect(try found.first?.update.get() == stored)
    }

    @Test func aDamagedRowsFileIsReportedNotRebuilt() throws {
        let fx = try ApplyFixture()
        _ = Self.modifiedPair(fx)
        _ = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        let rows = fx.location().applyFolder.appendingPathComponent("rows.json")
        try Data("{}".utf8).write(to: rows)
        let found = ApplyEngine.unrecordedApplies(
            in: URL(fileURLWithPath: fx.applies), isRecorded: { _ in false })
        #expect(found.count == 1)
        #expect(throws: ApplyError.self) { try found.first?.update.get() }
    }

    // MARK: B-3

    /// B-3: the person removes a folder the apply made and marked done, then chooses Finish.
    /// Finish makes it again but writes no second mark, so the journal stays readable and a
    /// later Undo works.
    @Test func finishAfterAMarkedOperationWasUndoneKeepsTheJournalReadable() throws {
        let fx = try ApplyFixture()
        let before = fx.tree
        fx.added("new/add.txt", "added")
        #expect(throws: ApplyError.stopped(.beforeOperation(1))) {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: .stop(at: .beforeOperation(1)),
                now: applyNow)
        }
        guard
            case .interrupted(let contents) = try JournalReader.read(
                folder: fx.location().applyFolder)
        else {
            Issue.record("no interrupted journal")
            return
        }
        #expect(contents.operations.first?.op == .mkdir)
        #expect(contents.marked == [0])
        #expect(rmdir(fx.project + "/new") == 0)

        let finish = try ApplyEngine.resumeApply(
            at: fx.location(), choice: .finish, now: applyNow)
        #expect(finish.status == .applied)
        #expect(fx.read("new/add.txt") == "added")
        #expect(ApplyEngine.state(of: fx.location().applyFolder) == .complete)

        let undo = try ApplyEngine.undo(at: fx.location(), now: applyNow)
        #expect(undo.status == .undone)
        #expect(fx.tree == before)
    }

    // MARK: B-5

    /// Security negative test (B-5): a `.git` part with a default-ignorable code point is
    /// refused by the planner, not first by SafeFS during the apply.
    @Test func thePlannerRefusesAGitPartWithAnIgnorableCodePoint() {
        for path in [".g\u{200D}it/x", "sub/.G\u{00AD}IT/hooks/pre-commit"] {
            let plan = F.plan([F.added(path)], files: ["ok.txt": F.file(F.h1)])
            if case .notAppliable = plan.files[0].verdict {
            } else {
                Issue.record("\(path) was not refused: \(plan.files[0].verdict)")
            }
            #expect(plan.files[0].outcome == .refused)
            #expect(plan.operations.isEmpty)
        }
    }

    /// Security negative test (B-5): the record checker refuses the same paths.
    @Test func theCheckerRefusesAGitPartWithAnIgnorableCodePoint() {
        for path in [".g\u{200D}it/x", "sub/.G\u{00AD}IT/hooks/pre-commit"] {
            let failure = Wire.check([Wire.added(path), Wire.summary(added: 1)])
            #expect(failure?.kind == .badRecord, "\(path): \(String(describing: failure))")
            #expect(failure?.message.contains(".git") == true, "\(path)")
        }
    }

    // MARK: B-6

    /// B-6: a read-only file that gains its execute bit gets the quarantine attribute and its
    /// final mode.
    @Test func aReadOnlyFileGainsQuarantineAndItsMode() throws {
        let fx = try ApplyFixture()
        fx.put("ro.sh", "#!/bin/sh\n", mode: 0o444)
        fx.modeChanged("ro.sh", "#!/bin/sh\n", from: 0o444, to: 0o555)
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.status == .applied, "\(report.kept)")
        #expect(fx.tree["ro.sh"] == "555:#!/bin/sh\n")
        #expect(getxattr(fx.project + "/ro.sh", "com.apple.quarantine", nil, 0, 0, 0) > 0)
    }

    /// B-6: when the attribute fails, the extra write bit is taken away again and the
    /// rollback finds the file as it was.
    @Test func aFailedQuarantineOnAReadOnlyFileLeavesItsMode() throws {
        let fx = try ApplyFixture()
        fx.put("ro.sh", "#!/bin/sh\n", mode: 0o444)
        let before = fx.tree
        fx.modeChanged("ro.sh", "#!/bin/sh\n", from: 0o444, to: 0o555)
        let faults = ApplyFaults(safeFS: FaultPoint { call, _ in call == .setxattr ? EIO : nil })
        let report = try ApplyEngine.apply(
            fx.request(), at: fx.location(), faults: faults, now: applyNow)
        guard case .rolledBack = report.status else {
            Issue.record("expected a rollback, got \(report.status)")
            return
        }
        #expect(fx.tree == before)
        #expect(report.kept.isEmpty)
    }

    // MARK: B-13 (a)

    /// B-13 (a): a protected name spelt with a character that folds to an ASCII letter is
    /// still protected.
    @Test func aProtectedNameWithAKelvinSignIsProtected() {
        let p = ProtectedPaths()
        #expect(p.matches("Ma\u{212A}efile"))
        #expect(p.matches("sub/MA\u{212A}EFILE"))
        #expect(p.matches("build/rules.m\u{212A}"))
        #expect(!p.matches("Ma\u{212A}efile.txt"))
    }
}
