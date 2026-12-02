import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Crash recovery, rollback and concurrent saves over a plan with every operation kind
/// (H19, H21, H22, H25, H33; AI-10; ADR 0007).
@Suite struct ApplyRecoveryTests {
    /// Every stop point of a mixed plan, until the plan runs through.
    static func steps() throws -> [ApplyStep] {
        let fx = try ApplyFixture()
        _ = fx.mixed()
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        let count = report.store?.apply?.files.count ?? 0
        let ops = try #require(
            { () -> [JournalOperation]? in
                if case .complete(let c) = try JournalReader.read(folder: fx.location().applyFolder)
                {
                    return c.operations
                }
                return nil
            }())
        #expect(count > 0)
        let kinds = Set(ops.map(\.op))
        #expect(kinds == Set(JournalOperationKind.allCases), "plan kinds: \(kinds)")
        return [.beforeJournal]
            + ops.flatMap { [ApplyStep.beforeOperation($0.seq), .afterOperation($0.seq)] }
            + [.beforeEnd]
    }

    /// AI-10 and the ADR 0007 test "crash recovery during Apply".
    @Test func ai10KillAtEveryStepThenFinishOrUndo() throws {
        for step in try Self.steps() {
            for choice in [ResumeChoice.finish, .undo] {
                let fx = try ApplyFixture()
                let trees = fx.mixed()
                #expect(throws: ApplyError.stopped(step)) {
                    try ApplyEngine.apply(
                        fx.request(), at: fx.location(), faults: .stop(at: step), now: applyNow)
                }
                let folder = fx.location().applyFolder
                if step == .beforeJournal {
                    #expect(ApplyEngine.state(of: folder) == .none)
                    #expect(fx.tree == trees.before)
                    continue
                }
                #expect(ApplyEngine.state(of: folder) == .interrupted, "\(step)")
                #expect(
                    ApplyEngine.interruptedApplies(in: URL(fileURLWithPath: fx.applies))
                        == [folder])
                let report = try ApplyEngine.resumeApply(
                    at: fx.location(), choice: choice, now: applyNow)
                let wanted = choice == .finish ? trees.after : trees.before
                #expect(fx.tree == wanted, "\(step) \(choice)")
                #expect(report.kept.isEmpty, "\(step) \(choice): \(report.kept)")
                #expect(fx.temporaryLeftovers.isEmpty)
                #expect(
                    ApplyEngine.state(of: folder) == (choice == .finish ? .complete : .rolledBack))
                if choice == .finish {
                    #expect(report.store?.decisions["edit.txt"] == .applied)
                    #expect(report.store?.apply != nil)
                }
            }
        }
    }

    /// A kill in the middle of each SafeFS call: the call fails, then the engine stops before
    /// its rollback. Recovery must still reach the full after-state or the exact before-state.
    @Test func killInsideEverySafeFSCallThenFinishOrUndo() throws {
        for choice in [ResumeChoice.finish, .undo] {
            var call = 0
            while true {
                let fx = try ApplyFixture()
                let trees = fx.mixed()
                let hook = CallHook(at: call) { _, _ in EIO }
                var faults = ApplyFaults.stop(at: .beforeRollback)
                faults.safeFS = hook.fault
                do {
                    _ = try ApplyEngine.apply(
                        fx.request(), at: fx.location(), faults: faults, now: applyNow)
                    #expect(hook.reached == false)
                    break
                } catch ApplyError.stopped(.beforeRollback) {}
                let report = try ApplyEngine.resumeApply(
                    at: fx.location(), choice: choice, now: applyNow)
                #expect(
                    fx.tree == (choice == .finish ? trees.after : trees.before),
                    "call \(call) \(choice): \(report.kept)")
                #expect(fx.temporaryLeftovers.isEmpty, "call \(call) \(choice)")
                call += 1
                #expect(call < 500)
                if call >= 500 { break }
            }
        }
    }

    /// H22: a write error at any SafeFS call rolls back to the exact before-state.
    @Test func writeErrorAtEveryCallRollsBack() throws {
        var call = 0
        while call < 500 {
            let fx = try ApplyFixture()
            let trees = fx.mixed()
            let hook = CallHook(at: call) { _, _ in EIO }
            let report = try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: ApplyFaults(safeFS: hook.fault),
                now: applyNow)
            if !hook.reached {
                #expect(report.status == .applied)
                break
            }
            guard case .rolledBack = report.status else {
                Issue.record("call \(call): \(report.status)")
                break
            }
            #expect(fx.tree == trees.before, "call \(call): \(report.kept)")
            #expect(report.kept.isEmpty, "call \(call)")
            #expect(fx.temporaryLeftovers.isEmpty, "call \(call)")
            #expect(report.store == nil)
            #expect(ApplyEngine.state(of: fx.location().applyFolder) == .rolledBack)
            call += 1
        }
        #expect(call > 10)
    }

    /// A journal write that fails (a `done` mark) also rolls back.
    @Test func journalWriteErrorRollsBack() throws {
        let fx = try ApplyFixture()
        let trees = fx.mixed()
        let faults = ApplyFaults(journal: { step in
            if step == .done(2) { throw JournalError.io(call: "write", errno: ENOSPC) }
        })
        let report = try ApplyEngine.apply(
            fx.request(), at: fx.location(), faults: faults, now: applyNow)
        #expect(
            report.status
                == .rolledBack(
                    ApplyEngine.mapped(
                        JournalError.io(
                            call: "write", errno: ENOSPC))))
        if case .rolledBack(let error) = report.status { #expect(error.code == .capacity) }
        #expect(fx.tree == trees.before)
    }

    /// Another program saves `edit.txt` at each SafeFS call. Its bytes are never lost: they
    /// stay at the name and nothing else of the person's is changed.
    @Test func concurrentSaveAtEveryCallIsNeverLost() throws {
        var call = 0
        while call < 500 {
            let fx = try ApplyFixture()
            let trees = fx.mixed()
            let project = fx.project
            let hook = CallHook(at: call) { _, _ in
                let side = project + "/person-save"
                FileManager.default.createFile(atPath: side, contents: Data("person".utf8))
                rename(side, project + "/edit.txt")
                return nil
            }
            let report = try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: ApplyFaults(safeFS: hook.fault),
                now: applyNow)
            guard hook.reached else { break }
            #expect(fx.read("edit.txt") == "person", "call \(call): \(report.status)")
            #expect(fx.temporaryLeftovers.isEmpty, "call \(call)")
            var expected = report.status == .applied ? trees.after : trees.before
            expected["edit.txt"] = "644:person"
            #expect(fx.tree == expected, "call \(call): \(report.status)")
            call += 1
        }
        #expect(call > 10)
    }

    /// H33: a left temporary file is removed only when it holds `after`; the person's own
    /// version is moved back or listed, never removed.
    @Test func temporaryFilesFollowTheContentRule() throws {
        for choice in [ResumeChoice.finish, .undo] {
            let fx = try ApplyFixture()
            fx.put("a.txt", "base")
            fx.put("b.txt", "b-base")
            fx.put("c.txt", "c-base")
            fx.modified("a.txt", base: "base", agent: "agent")
            fx.modified("b.txt", base: "b-base", agent: "b-agent")
            fx.modified("c.txt", base: "c-base", agent: "c-agent")
            #expect(throws: ApplyError.stopped(.beforeOperation(0))) {
                try ApplyEngine.apply(
                    fx.request(), at: fx.location(), faults: .stop(at: .beforeOperation(0)),
                    now: applyNow)
            }
            guard
                case .interrupted(let contents) = try JournalReader.read(
                    folder: fx.location().applyFolder)
            else {
                Issue.record("no interrupted journal")
                return
            }
            func temp(_ path: String) -> String {
                contents.operations.first { $0.path == path }!.tempName!
            }
            // a.txt: a swap happened, then the kill. The name holds A, the temp holds B.
            fx.put("a.txt", "agent")
            fx.put(temp("a.txt"), "base")
            // b.txt: the temp holds A (a new file not yet swapped in).
            fx.put(temp("b.txt"), "b-agent")
            // c.txt: the temp holds something unknown.
            fx.put(temp("c.txt"), "unknown")
            let report = try ApplyEngine.resumeApply(
                at: fx.location(), choice: choice, now: applyNow)
            #expect(fx.read(temp("b.txt")) == nil, "\(choice)")
            #expect(fx.read(temp("c.txt")) == "unknown", "\(choice)")
            #expect(report.kept.contains { $0.path == temp("c.txt") })
            if choice == .undo {
                #expect(fx.read("a.txt") == "base")
                #expect(fx.read(temp("a.txt")) == nil)
            } else {
                // No checked copy in pre/: the person's version stays and is listed.
                #expect(fx.read("a.txt") == "agent")
                #expect(fx.read(temp("a.txt")) == "base")
                #expect(report.kept.contains { $0.path == temp("a.txt") })
            }
        }
    }

    @Test func damagedJournalChangesNothing() throws {
        let fx = try ApplyFixture()
        _ = fx.mixed()
        #expect(throws: ApplyError.stopped(.afterOperation(2))) {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: .stop(at: .afterOperation(2)),
                now: applyNow)
        }
        let file = fx.location().applyFolder.appendingPathComponent(JournalFormat.fileName)
        var text = try String(contentsOf: file, encoding: .utf8)
        let range = try #require(text.range(of: "\"path\""))
        text.replaceSubrange(range, with: "\"pa#h\"")
        try text.write(to: file, atomically: false, encoding: .utf8)
        let middle = fx.tree
        guard case .damaged = ApplyEngine.state(of: fx.location().applyFolder) else {
            Issue.record("the journal should read as damaged")
            return
        }
        for choice in [ResumeChoice.finish, .undo] {
            #expect {
                try ApplyEngine.resumeApply(at: fx.location(), choice: choice, now: applyNow)
            } throws: { error in
                if case ApplyError.journalDamaged = error { return true }
                return false
            }
        }
        #expect(fx.tree == middle)
    }

    @Test func tornJournalTailIsDroppedAndFinishWorks() throws {
        let fx = try ApplyFixture()
        let trees = fx.mixed()
        #expect(throws: ApplyError.stopped(.afterOperation(3))) {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: .stop(at: .afterOperation(3)),
                now: applyNow)
        }
        let file = fx.location().applyFolder.appendingPathComponent(JournalFormat.fileName)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"v\":1,\"t\":\"do".utf8))
        try handle.close()
        #expect(ApplyEngine.state(of: fx.location().applyFolder) == .interrupted)
        let report = try ApplyEngine.resumeApply(
            at: fx.location(), choice: .finish, now: applyNow)
        #expect(report.status == .applied)
        #expect(fx.tree == trees.after)
        #expect(ApplyEngine.state(of: fx.location().applyFolder) == .complete)
    }

    /// Security negative test: recovery refuses a journal of another project folder.
    @Test func recoveryRefusesAnotherProjectFolder() throws {
        let fx = try ApplyFixture()
        _ = fx.mixed()
        #expect(throws: ApplyError.stopped(.afterOperation(1))) {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: .stop(at: .afterOperation(1)),
                now: applyNow)
        }
        let middle = fx.tree
        let other = FolderIdentity(device: 1, inode: 2)
        #expect {
            try ApplyEngine.resumeApply(
                at: fx.location(identity: other), choice: .undo, now: applyNow)
        } throws: { error in
            if case ApplyError.journalDamaged = error { return true }
            return false
        }
        #expect(fx.tree == middle)
    }

    @Test func undoNeedsAFinishedApplyAndItsCopies() throws {
        let fx = try ApplyFixture()
        _ = fx.mixed()
        _ = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        try FileManager.default.removeItem(at: fx.location().preFolder)
        let after = fx.tree
        #expect {
            try ApplyEngine.undo(at: fx.location(), now: applyNow)
        } throws: { error in
            if case ApplyError.invalidState = error { return true }
            return false
        }
        #expect(fx.tree == after)
    }

    /// Security negative test: a damaged copy in `pre/` is never written back.
    @Test func undoNeverRestoresADamagedCopy() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.modified("a.txt", base: "base", agent: "agent")
        _ = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        let copy = fx.location().preFolder.appendingPathComponent("0").path
        #expect(FileManager.default.fileExists(atPath: copy))
        try Data("evil".utf8).write(to: URL(fileURLWithPath: copy))
        let undo = try ApplyEngine.undo(at: fx.location(), now: applyNow)
        #expect(fx.read("a.txt") == "agent")
        #expect(undo.kept.map(\.path) == ["a.txt"])
    }
}
