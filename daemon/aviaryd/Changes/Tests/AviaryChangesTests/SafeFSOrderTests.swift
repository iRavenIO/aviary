import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Tests for the findings A2-1, A2-2, A2-3, A2-5 and A2-9 of `docs/plans/m4-review-a2.md`:
/// the order of H19, files left under a temporary name, and temporary names chosen by the
/// caller.
@Suite struct SafeFSOrderTests {
    typealias Fix = SafeFSReviewFixTests

    @Test func hashByNameStopsBeforeAnythingMoves() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "theirs")
        let root = try fx.open()
        let recorder = FaultRecorder()
        var preserved = false
        #expect(throws: SafeFSError.changed(path: "f")) {
            try root.unlinkFile(
                path("f"), expected: Fix.hash("old"), preserve: { _ in preserved = true },
                fault: recorder.fault)
        }
        #expect(throws: SafeFSError.changed(path: "f")) {
            try root.atomicWrite(
                path("f"), from: .bytes([1]), mode: 0o644, replacing: true,
                expected: Fix.hash("old"), preserve: { _ in preserved = true },
                fault: recorder.fault)
        }
        #expect(!preserved)
        #expect(recorder.calls.isEmpty)
        #expect(fx.read("f") == "theirs")
        #expect(fx.names() == [Array("f".utf8)])
    }

    /// `preserve` runs while the file still has its name, before any rename (H19, A2-3).
    @Test(arguments: [false, true])
    func preserveRunsBeforeTheRename(_ replace: Bool) throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let recorder = FaultRecorder()
        var seenAtName: String?
        var callsBefore: [SafeFSCall] = []
        let preserve: (RegularFile) throws -> Void = { file in
            seenAtName = fx.read("f")
            callsBefore = recorder.calls
            try root.copyOut(file, toFolder: fx.outside, as: "pre")
        }
        if replace {
            try root.atomicWrite(
                path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
                expected: Fix.hash("old"), preserve: preserve, fault: recorder.fault)
            #expect(fx.read("f") == "agent")
        } else {
            try root.unlinkFile(
                path("f"), expected: Fix.hash("old"), preserve: preserve, fault: recorder.fault)
            #expect(fx.read("f") == nil)
        }
        #expect(seenAtName == "old")
        #expect(!callsBefore.contains(.rename))
        #expect(recorder.calls.contains(.rename))
        #expect(fx.read("pre", in: fx.outside) == "old")
        #expect(Fix.leftovers(fx).isEmpty)
    }

    /// A save by name that lands inside `preserve` is caught on the descriptor after the move;
    /// the file goes back and the save keeps the name.
    @Test(arguments: [false, true])
    func saveInsidePreserveIsKept(_ replace: Bool) throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let target = fx.rootPath + "/f"
        let preserve: (RegularFile) throws -> Void = { file in
            try root.copyOut(file, toFolder: fx.outside, as: "pre")
            Fix.editorSave(target, "editor")
        }
        #expect(throws: SafeFSError.changed(path: "f")) {
            if replace {
                try root.atomicWrite(
                    path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
                    expected: Fix.hash("old"), preserve: preserve)
            } else {
                try root.unlinkFile(path("f"), expected: Fix.hash("old"), preserve: preserve)
            }
        }
        #expect(fx.read("f") == "editor")
        #expect(fx.read("pre", in: fx.outside) == "old")
        #expect(fx.names() == [Array("f".utf8)])
    }

    /// A save by name after the move aside or the swap, when the call then succeeds: the save
    /// keeps the name, the old file is in pre/ and nothing is left behind.
    @Test(arguments: [false, true])
    func saveAfterTheMoveSurvivesASuccessfulCall(_ replace: Bool) throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let target = fx.rootPath + "/f"
        let fault = FaultPoint { call, _ in
            if call == .unlink { Fix.editorSave(target, "editor") }
            return nil
        }
        let preserve: (RegularFile) throws -> Void = {
            try root.copyOut($0, toFolder: fx.outside, as: "pre")
        }
        if replace {
            try root.atomicWrite(
                path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
                expected: Fix.hash("old"), preserve: preserve, fault: fault)
        } else {
            try root.unlinkFile(
                path("f"), expected: Fix.hash("old"), preserve: preserve, fault: fault)
        }
        #expect(fx.read("f") == "editor")
        #expect(fx.read("pre", in: fx.outside) == "old")
        #expect(fx.names() == [Array("f".utf8)])
    }

    /// Delete: a new file takes the name before the move back. Nothing is overwritten and the
    /// error names the temporary file (A2-1).
    @Test func deleteReportsAFileStrandedByANewName() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let aside = ProjectRoot.makeTemporaryName()
        let target = fx.rootPath + "/f"
        let fault = FaultPoint { call, _ in
            guard call == .unlink else { return nil }
            FileManager.default.createFile(atPath: target, contents: Data("new".utf8))
            return EIO
        }
        let cause = SafeFSError.system(call: "unlink", path: "f", errno: EIO).description
        #expect(throws: SafeFSError.strandedAside(path: "f", aside: aside, cause: cause)) {
            try root.unlinkFile(path("f"), tempName: aside, fault: fault)
        }
        #expect(fx.read("f") == "new")
        #expect(fx.read(aside) == "old")
        let error = SafeFSError.strandedAside(path: "d/f", aside: aside, cause: cause)
        #expect(error.description.contains("d/" + aside))
        #expect(error.aviaryError.code == .conflict)
    }

    /// Replace: the name is removed before the swap back. No swap runs; the old file is
    /// reported under its temporary name (A2-1, A2-2).
    @Test func replaceReportsAFileStrandedByARemovedName() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let aside = ProjectRoot.makeTemporaryName()
        let target = fx.rootPath + "/f"
        let fault = FaultPoint { call, _ in
            guard call == .unlink else { return nil }
            unlink(target)
            return EIO
        }
        let cause = SafeFSError.system(call: "unlink", path: "f", errno: EIO).description
        #expect(throws: SafeFSError.strandedAside(path: "f", aside: aside, cause: cause)) {
            try root.atomicWrite(
                path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
                tempName: aside, fault: fault)
        }
        #expect(fx.read("f") == nil)
        #expect(fx.read(aside) == "old")
    }

    /// Replace: another program saves over the name after the swap, then the call fails. The
    /// save is not swapped away; the old file is reported (A2-2).
    @Test func replaceDoesNotSwapAwayALaterSave() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let aside = ProjectRoot.makeTemporaryName()
        let target = fx.rootPath + "/f"
        let fault = FaultPoint { call, _ in
            guard call == .unlink else { return nil }
            Fix.editorSave(target, "editor")
            return EIO
        }
        let cause = SafeFSError.system(call: "unlink", path: "f", errno: EIO).description
        #expect(throws: SafeFSError.strandedAside(path: "f", aside: aside, cause: cause)) {
            try root.atomicWrite(
                path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
                tempName: aside, fault: fault)
        }
        #expect(fx.read("f") == "editor")
        #expect(fx.read(aside) == "old")
        #expect(fx.names().count == 2)
    }

    @Test func passedTemporaryNameIsUsedAndABadOneRefused() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        try fx.file("g", "old")
        let root = try fx.open()
        let rootPath = fx.rootPath
        for replace in [false, true] {
            let aside = ProjectRoot.makeTemporaryName()
            #expect(ProjectRoot.isTemporaryName(aside))
            let seen = FaultRecorder()
            let hook = seen.fault.hook!
            let fault = FaultPoint { call, shown in
                // The old file sits under the name given when the unlink comes.
                if call == .unlink
                    && !FileManager.default.fileExists(atPath: rootPath + "/" + aside)
                {
                    return EBADF
                }
                return hook(call, shown)
            }
            if replace {
                try root.atomicWrite(
                    path("g"), from: .bytes([1]), mode: 0o644, replacing: true, tempName: aside,
                    fault: fault)
            } else {
                try root.unlinkFile(path("f"), tempName: aside, fault: fault)
            }
            #expect(seen.calls.contains(.unlink))
        }
        for bad in [
            "x", ".aviary-tmp-0123456789ABCDEF", ".aviary-tmp-0123",
            "../.aviary-tmp-0123456789abcdef", ".aviary-tmp-0123456789abcdeg",
        ] {
            #expect(!ProjectRoot.isTemporaryName(bad))
            #expect(throws: SafeFSError.self) {
                try root.atomicWrite(
                    path("n"), from: .bytes([1]), mode: 0o644, replacing: false, tempName: bad)
            }
            #expect(throws: SafeFSError.self) { try root.unlinkFile(path("g"), tempName: bad) }
        }
        #expect(fx.names() == [Array("g".utf8)])
        #expect(fx.read("g") == "\u{1}")
    }
}
