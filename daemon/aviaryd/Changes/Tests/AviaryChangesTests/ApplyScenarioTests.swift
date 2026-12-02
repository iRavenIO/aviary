import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// The AI tests of the M4 survey for the apply executor, and its refusals.
@Suite struct ApplyScenarioTests {
    @Test func ai1WrittenExactlyAndUndoRestores() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        let before = fx.tree
        fx.modified("a.txt", base: "base", agent: "agent")
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.status == .applied)
        #expect(fx.read("a.txt") == "agent")
        #expect(report.store?.decisions["a.txt"] == .applied)
        #expect(ApplyEngine.state(of: fx.location().applyFolder) == .complete)
        let undo = try ApplyEngine.undo(at: fx.location(), now: applyNow + 1)
        #expect(undo.status == .undone)
        #expect(undo.kept.isEmpty)
        #expect(fx.tree == before)
        #expect(undo.store?.decisions["a.txt"] == .pending)
        #expect(undo.store?.undone == true)
    }

    @Test(arguments: [ConflictResolution.keepMine, .takeAgents, .keepBoth])
    func ai2ConflictChoices(_ choice: ConflictResolution) throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "mine")
        fx.modified("a.txt", base: "base", agent: "agent")
        let review = try ApplyEngine.review(fx.request(), at: fx.location())
        #expect(review.conflicts == ["a.txt"])
        let report = try ApplyEngine.apply(
            fx.request(resolutions: ["a.txt": choice]), at: fx.location(), now: applyNow)
        #expect(report.status == .applied)
        switch choice {
        case .keepMine:
            #expect(fx.read("a.txt") == "mine")
            #expect(report.store?.decisions["a.txt"] == .skipped)
        case .takeAgents:
            #expect(fx.read("a.txt") == "agent")
        case .keepBoth:
            #expect(fx.read("a.txt") == "mine")
            let other = try #require(report.rows.first?.keptBothPath)
            #expect(fx.read(other) == "agent")
        }
    }

    @Test func ai3ChangeBetweenReviewAndApplyIsAConflict() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.modified("a.txt", base: "base", agent: "agent")
        #expect(try ApplyEngine.review(fx.request(), at: fx.location()).conflicts.isEmpty)
        fx.put("a.txt", "mine")
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.rows.first?.verdict == .conflict)
        #expect(report.rows.first?.decision == nil)
        #expect(fx.read("a.txt") == "mine")
    }

    /// Security negative test: the person saves while the write runs. The write's own check
    /// on the file it replaces (`expected:`) refuses, and the apply rolls back.
    @Test func ai3ChangeDuringTheWriteIsDetected() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.put("b.txt", "b-base")
        fx.modified("b.txt", base: "b-base", agent: "b-agent")
        fx.modified("a.txt", base: "base", agent: "agent")
        let project = fx.project
        let hook = CallHook(at: 0) { _, _ in
            let side = project + "/save.tmp"
            FileManager.default.createFile(atPath: side, contents: Data("mine".utf8))
            rename(side, project + "/a.txt")
            return nil
        }
        let report = try ApplyEngine.apply(
            fx.request(), at: fx.location(), faults: ApplyFaults(safeFS: hook.fault), now: applyNow)
        guard case .rolledBack(let error) = report.status else {
            Issue.record("expected a rollback, got \(report.status)")
            return
        }
        #expect(error.code == .conflict)
        #expect(fx.read("a.txt") == "mine")
        #expect(fx.read("b.txt") == "b-base")
        #expect(fx.temporaryLeftovers.isEmpty)
    }

    @Test func ai4LinkedFolderOnThePathIsNeverWritten() throws {
        let fx = try ApplyFixture()
        let outside = fx.base + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        #expect(symlink(outside, fx.project + "/link") == 0)
        fx.added("link/x.txt", "agent")
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.rows.first?.decision == nil)
        #expect((try FileManager.default.contentsOfDirectory(atPath: outside)).isEmpty)
    }

    @Test func ai5BadPathsAreRefused() throws {
        let fx = try ApplyFixture()
        for bad in ["../escape.txt", "/tmp/abs.txt", "a\u{0}b.txt", "x/../../y.txt"] {
            fx.changes.append(
                PlanChange(
                    path: bad, kind: .added, base: .absent,
                    agent: .file(hash: ApplyFixture.hash("x"), mode: 0o644)))
        }
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.rows.allSatisfy { $0.decision == nil })
        #expect(fx.tree.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fx.base + "/escape.txt"))
        #expect(!FileManager.default.fileExists(atPath: fx.base + "/y.txt"))
    }

    @Test func ai6NamesThatFoldTogetherAreNeverOverwritten() throws {
        let fx = try ApplyFixture()
        fx.put("README.md", "mine")
        fx.put("caf\u{E9}.txt", "nfc")
        fx.added("Readme.md", "agent")
        fx.added("cafe\u{301}.txt", "nfd")
        let before = fx.tree
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.rows.allSatisfy { $0.decision == nil })
        #expect(fx.tree == before)
    }

    @Test func ai7ExecutableScriptGetsQuarantine() throws {
        let fx = try ApplyFixture()
        fx.added("tool.sh", "#!/bin/sh\necho hi\n", mode: 0o755)
        fx.put("plain.sh", "#!/bin/sh\n")
        fx.modeChanged("plain.sh", "#!/bin/sh\n", from: 0o644, to: 0o755)
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.status == .applied)
        for name in ["tool.sh", "plain.sh"] {
            let size = getxattr(
                fx.project + "/" + name, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
            #expect(size > 0, "\(name) has no quarantine")
        }
        #expect(fx.tree["tool.sh"] == "755:#!/bin/sh\necho hi\n")
    }

    @Test func ai11UndoSkipsAndListsAnEditedFile() throws {
        let fx = try ApplyFixture()
        let trees = fx.mixed()
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.status == .applied)
        #expect(fx.tree == trees.after)
        fx.put("edit.txt", "person")
        let undo = try ApplyEngine.undo(at: fx.location(), now: applyNow + 1)
        #expect(undo.kept.map(\.path) == ["edit.txt"])
        #expect(fx.read("edit.txt") == "person")
        var expected = trees.before
        expected["edit.txt"] = "644:person"
        #expect(fx.tree == expected)
        #expect(undo.store?.decisions["edit.txt"] == nil)
        #expect(undo.store?.decisions["old.txt"] == .pending)
    }

    @Test func ai17MovedProjectIsRefusedAndNothingIsWritten() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.modified("a.txt", base: "base", agent: "agent")
        let location = fx.location()
        try FileManager.default.moveItem(atPath: fx.project, toPath: fx.base + "/moved")
        try FileManager.default.createDirectory(
            atPath: fx.project, withIntermediateDirectories: true)
        fx.put("a.txt", "base")
        #expect {
            try ApplyEngine.apply(fx.request(), at: location, now: applyNow)
        } throws: { error in
            if case ApplyError.rootRefused = error { return true }
            return false
        }
        #expect(fx.read("a.txt") == "base")
        #expect(!FileManager.default.fileExists(atPath: fx.applies))
    }

    @Test func ai19GitFolderIsNeverChanged() throws {
        let fx = try ApplyFixture()
        fx.put(".git/HEAD", "ref: refs/heads/main\n")
        fx.put(".git/index", "index")
        fx.put("a.txt", "base")
        let gitBefore = ApplyFixture.tree(fx.project + "/.git")
        fx.modified("a.txt", base: "base", agent: "agent")
        fx.added(".git/hooks/pre-commit", "#!/bin/sh\n", mode: 0o755)
        fx.modified(".GIT/index", base: "index", agent: "evil")
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        #expect(report.status == .applied)
        #expect(fx.read("a.txt") == "agent")
        #expect(ApplyFixture.tree(fx.project + "/.git") == gitBefore)
        #expect(report.rows.filter { $0.decision != nil }.map(\.path) == ["a.txt"])
    }

    // MARK: Refusals before the first write

    @Test func missingRenameFlagsAreRefused() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.modified("a.txt", base: "base", agent: "agent")
        #expect(throws: ApplyError.renameFlagsMissing) {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(),
                faults: ApplyFaults(renameFlagsSupported: { false }), now: applyNow)
        }
        #expect(fx.read("a.txt") == "base")
        #expect(!FileManager.default.fileExists(atPath: fx.applies))
    }

    @Test func theTemporaryVolumeSupportsTheRenameFlags() throws {
        let fx = try ApplyFixture()
        let root = try ProjectRoot(
            path: fx.project, expected: ApplyFixture.identity(fx.project), forbidden: [])
        #expect(root.supportsRenameFlags())
    }

    @Test func notEnoughSpaceIsRefusedBeforeAnyWrite() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.modified("a.txt", base: "base", agent: "a longer agent version")
        #expect {
            try ApplyEngine.apply(
                fx.request(), at: fx.location(), faults: ApplyFaults(freeBytes: { _ in 10 }),
                now: applyNow)
        } throws: { error in
            if case ApplyError.notEnoughSpace = error { return true }
            return false
        }
        #expect(fx.read("a.txt") == "base")
        #expect(!FileManager.default.fileExists(atPath: fx.applies))
    }

    @Test func anExistingApplyFolderIsRefused() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.modified("a.txt", base: "base", agent: "agent")
        try FileManager.default.createDirectory(
            atPath: fx.applies + "/1", withIntermediateDirectories: true)
        #expect {
            try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        } throws: { error in
            if case ApplyError.applyFolder = error { return true }
            return false
        }
        #expect(fx.read("a.txt") == "base")
    }

    /// Security negative test: a checkpoint file that does not hold the change set's A is
    /// never written into the project.
    @Test func aCheckpointThatChangedIsNotWritten() throws {
        let fx = try ApplyFixture()
        fx.put("a.txt", "base")
        fx.modified("a.txt", base: "base", agent: "agent")
        fx.put("a.txt", "tampered", in: fx.checkpoint)
        let report = try ApplyEngine.apply(fx.request(), at: fx.location(), now: applyNow)
        guard case .rolledBack = report.status else {
            Issue.record("expected a rollback, got \(report.status)")
            return
        }
        #expect(fx.read("a.txt") == "base")
    }
}
