import CryptoKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Tests for the SafeFS findings A-1, A-3, A-4, A-5, A-10 and A-11 of `docs/plans/m4-review-a.md`.
@Suite struct SafeFSReviewFixTests {
    /// A plain file outside the root with `mode`, opened read only, as a write source.
    final class PlainSource {
        let fd: Int32

        init(_ fx: SafeFSFixture, _ text: String, mode: mode_t) throws {
            let file = fx.base + "/source-\(UUID().uuidString)"
            try Data(text.utf8).write(to: URL(fileURLWithPath: file))
            precondition(chmod(file, mode) == 0)
            fd = Darwin.open(file, O_RDONLY)
            precondition(fd >= 0)
        }

        deinit {
            Darwin.close(fd)
        }
    }

    /// Replaces the file at `target` the way an editor saves: a new file renamed over it.
    static func editorSave(_ target: String, _ text: String) {
        let side = target + ".save"
        precondition(FileManager.default.createFile(atPath: side, contents: Data(text.utf8)))
        precondition(rename(side, target) == 0)
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The temporary names left in a folder of the root.
    static func leftovers(_ fx: SafeFSFixture, _ folder: String = "") -> [String] {
        fx.names(folder).map { String(decoding: $0, as: UTF8.self) }
            .filter { $0.hasPrefix(".aviary-tmp-") }
    }

    // MARK: A-1 read-only sources

    @Test(arguments: [mode_t(0o444), 0o400, 0o555])
    func readOnlySourceIsClonedAndWritten(_ mode: mode_t) throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let source = try PlainSource(fx, "agent", mode: mode)
        let made = try root.atomicWrite(
            path("n"), from: .descriptor(source.fd), mode: 0o644, replacing: false)
        #expect(made.cloned)
        #expect(fx.read("n") == "agent")
        #expect(fx.mode("n") == 0o644)
        try root.atomicWrite(
            path("f"), from: .descriptor(source.fd), mode: 0o600, replacing: true,
            expected: Self.hash("old"))
        #expect(fx.read("f") == "agent")
        #expect(fx.mode("f") == 0o600)
        #expect(Self.leftovers(fx).isEmpty)
        // A read-only result with quarantine: the attribute goes on before the final mode.
        try root.atomicWrite(
            path("run"), from: .descriptor(source.fd), mode: 0o555, replacing: false,
            quarantine: true)
        #expect(fx.mode("run") == 0o555)
        #expect(
            SafeFSWriteTests.attribute(fx.rootPath + "/run", "com.apple.quarantine") != nil)
    }

    @Test(arguments: [false, true])
    func readOnlyProjectFileIsCopiedOut(_ noClone: Bool) throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "mine")
        precondition(chmod(fx.rootPath + "/f", 0o444) == 0)
        let root = try fx.open()
        let fault = FaultPoint { call, _ in noClone && call == .clone ? ENOTSUP : nil }
        let hash = try root.copyOut(path("f"), toFolder: fx.outside, as: "1", fault: fault)
        #expect(hash == Self.hash("mine"))
        #expect(fx.read("1", in: fx.outside) == "mine")
        // The read-only file can be deleted and replaced with its old content saved.
        try root.atomicWrite(
            path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
            expected: hash,
            preserve: { try root.copyOut($0, toFolder: fx.outside, as: "2", fault: fault) })
        #expect(fx.read("2", in: fx.outside) == "mine")
        try root.unlinkFile(
            path("f"), expected: Self.hash("agent"),
            preserve: { try root.copyOut($0, toFolder: fx.outside, as: "3", fault: fault) })
        #expect(fx.read("3", in: fx.outside) == "agent")
        #expect(fx.names().isEmpty)
    }

    // MARK: A-3 check and act on the same file

    @Test func deleteSavesTheFileThenRemovesIt() throws {
        let fx = try SafeFSFixture()
        try fx.folder("d")
        try fx.file("d/f", "old")
        let root = try fx.open()
        var saved: String?
        try root.unlinkFile(
            path("d/f"), expected: Self.hash("old"),
            preserve: { saved = try root.copyOut($0, toFolder: fx.outside, as: "1") })
        #expect(saved == Self.hash("old"))
        #expect(fx.read("1", in: fx.outside) == "old")
        #expect(fx.names("d").isEmpty)
    }

    /// Without the fix the check (hash) and the unlink went by name, so a save in between was
    /// lost. Now the file that arrives under the temporary name is checked; the save survives.
    @Test(arguments: [false, true])
    func deleteKeepsAFileSavedJustBeforeTheRename(_ inPlace: Bool) throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        let target = fx.rootPath + "/f"
        let fault = FaultPoint { call, _ in
            if call == .rename {
                if inPlace {
                    try? Data("editor".utf8).write(to: URL(fileURLWithPath: target))
                } else {
                    Self.editorSave(target, "editor")
                }
            }
            return nil
        }
        var preserved = false
        #expect(throws: SafeFSError.changed(path: "f")) {
            try root.unlinkFile(
                path("f"), expected: Self.hash("old"), preserve: { _ in preserved = true },
                fault: fault)
        }
        // H19: the copy to pre/ comes first; the save is caught after the move.
        #expect(preserved)
        #expect(fx.read("f") == "editor")
        #expect(fx.names() == [Array("f".utf8)])
    }

    /// Without the fix the hash and the rename went by name, so a save in between was
    /// replaced and lost. Now the file swapped out is checked and swapped back.
    @Test(arguments: SourceKind.allCases)
    func replaceKeepsAFileSavedJustBeforeTheSwap(_ kind: SourceKind) throws {
        do {
            let fx = try SafeFSFixture()
            try fx.file("f", "old")
            let root = try fx.open()
            let target = fx.rootPath + "/f"
            var preserved = false
            let source = try PlainSource(fx, "agent", mode: 0o644)
            let from: WriteSource =
                kind == .bytes ? .bytes(Array("agent".utf8)) : .descriptor(source.fd)
            #expect(throws: SafeFSError.changed(path: "f")) {
                try root.atomicWrite(
                    path("f"), from: from, mode: 0o644, replacing: true,
                    expected: Self.hash("old"), preserve: { _ in preserved = true },
                    fault: FaultPoint { call, _ in
                        if call == .rename { Self.editorSave(target, "editor") }
                        if call == .clone && kind == .copy { return ENOTSUP }
                        return nil
                    })
            }
            #expect(preserved)
            #expect(fx.read("f") == "editor", "\(kind)")
            #expect(fx.names() == [Array("f".utf8)], "\(kind)")
        }
    }

    @Test func replaceSavesTheOldFileAndAFailedSaveSwapsBack() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        chmod(fx.rootPath + "/f", 0o640)
        let root = try fx.open()
        struct Refused: Error {}
        #expect(throws: Refused.self) {
            try root.atomicWrite(
                path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
                expected: Self.hash("old"), preserve: { _ in throw Refused() })
        }
        #expect(fx.read("f") == "old")
        #expect(fx.mode("f") == 0o640)
        #expect(fx.names() == [Array("f".utf8)])
        try root.atomicWrite(
            path("f"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true,
            expected: Self.hash("old"),
            preserve: { try root.copyOut($0, toFolder: fx.outside, as: "pre") })
        #expect(fx.read("f") == "agent")
        #expect(fx.read("pre", in: fx.outside) == "old")
        #expect(fx.names() == [Array("f".utf8)])
    }

    @Test func deleteWithAFailedSavePutsTheFileBack() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        let root = try fx.open()
        struct Refused: Error {}
        #expect(throws: Refused.self) {
            try root.unlinkFile(path("f"), preserve: { _ in throw Refused() })
        }
        #expect(fx.read("f") == "old")
        #expect(fx.names() == [Array("f".utf8)])
    }

    /// A link swapped in for the file just before the rename is put back, never followed.
    @Test func linkSwappedInBeforeTheRenameIsPutBack() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        try fx.file("secret", "outside", in: fx.outside)
        let root = try fx.open()
        let target = fx.rootPath + "/f"
        let secret = fx.outside + "/secret"
        let swap = FaultPoint { call, _ in
            if call == .rename {
                unlink(target)
                symlink(secret, target)
            }
            return nil
        }
        #expect(throws: SafeFSError.changed(path: "f")) {
            try root.unlinkFile(path("f"), fault: swap)
        }
        var st = stat()
        #expect(lstat(target, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK)
        unlink(target)
        try fx.file("f", "old")
        #expect(throws: SafeFSError.changed(path: "f")) {
            try root.atomicWrite(
                path("f"), from: .bytes([1]), mode: 0o644, replacing: true, fault: swap)
        }
        #expect(lstat(target, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK)
        #expect(fx.read("secret", in: fx.outside) == "outside")
        #expect(fx.names() == [Array("f".utf8)])
    }

    @Test func hardLinkedFileIsNotDeletedOrReplaced() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "old")
        #expect(link(fx.rootPath + "/f", fx.outside + "/other") == 0)
        let root = try fx.open()
        #expect(throws: SafeFSError.hardLinked(path: "f")) { try root.unlinkFile(path("f")) }
        #expect(throws: SafeFSError.hardLinked(path: "f")) {
            try root.atomicWrite(path("f"), from: .bytes([1]), mode: 0o644, replacing: true)
        }
        #expect(fx.read("f") == "old")
    }

    // MARK: A-4 .git

    @Test(arguments: [
        ".GIT/hooks/pre-commit", "a/.Git/config", ".git", "x/.git/y", ".g\u{200B}it/config",
    ])
    func gitPartIsRefusedEverywhere(_ text: String) throws {
        let fx = try SafeFSFixture()
        let parts = text.split(separator: "/").map(String.init)
        if parts.count > 1 { try fx.folder(parts.dropLast().joined(separator: "/")) }
        try fx.file(text, "mine")
        let root = try fx.open()
        let refused = SafeFSError.gitFolder(path: text)
        let target = try path(text)
        #expect(throws: refused) {
            try root.atomicWrite(target, from: .bytes([1]), mode: 0o755, replacing: true)
        }
        #expect(throws: refused) {
            try root.atomicWrite(target, from: .bytes([1]), mode: 0o755, replacing: false)
        }
        #expect(throws: refused) { try root.unlinkFile(target) }
        #expect(throws: refused) { try root.setMode(target, 0o755) }
        #expect(throws: refused) { try root.copyOut(target, toFolder: fx.outside, as: "1") }
        let below = SafeFSError.gitFolder(path: text + "/x")
        #expect(throws: below) { try root.makeParentFolders(of: try path(text + "/x")) }
        #expect(throws: below) { try root.makeFolder(try path(text + "/x")) }
        #expect(throws: refused) { try root.removeFolder(target) }
        #expect(fx.read(text) == "mine")
        #expect(fx.mode(text) == 0o644)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: fx.outside)) == [])
        #expect(refused.aviaryError.code == .invalidState)
    }

    @Test func namesNearGitAreAllowed() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        for text in [".github/x", "x.git", ".gitignore", "git/x", ".gitx/y"] {
            _ = try root.makeParentFolders(of: path(text))
            try root.atomicWrite(path(text), from: .bytes([1]), mode: 0o644, replacing: false)
        }
    }

    // MARK: A-5 name cache

    /// Without the cache every write listed the folder and folded every name in it: 5,000
    /// files cost about 12.5 million folds.
    @Test func manyNewFilesInOneFolderAreFast() throws {
        let fx = try SafeFSFixture()
        try fx.folder("many")
        let root = try fx.open()
        let names = FolderNames()
        for index in 0..<5_000 {
            try root.atomicWrite(
                path("many/f\(index)"), from: .bytes([UInt8(index & 0xFF)]), mode: 0o644,
                replacing: false, names: names)
        }
        // The count of listings is the check, not the time taken: a time limit fails under
        // load. One listing for 5,000 writes shows the cache is used.
        #expect(names.listings == 1)
        #expect(fx.names("many").count == 5_000)
    }

    @Test func cacheRefusesACollisionAndFollowsChanges() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        let names = FolderNames()
        let dir = Darwin.open(fx.rootPath, O_RDONLY | O_DIRECTORY)
        defer { Darwin.close(dir) }
        try root.atomicWrite(
            path("README.md"), from: .bytes([1]), mode: 0o644, replacing: false, names: names)
        // The cache alone, without the stored-name check of the volume.
        #expect(throws: SafeFSError.collision(path: "Readme.md", existing: "README.md")) {
            try names.check("Readme.md", in: dir, folder: "")
        }
        #expect(throws: SafeFSError.collision(path: "Readme.md", existing: "README.md")) {
            try root.atomicWrite(
                path("Readme.md"), from: .bytes([2]), mode: 0o644, replacing: false,
                names: names)
        }
        try names.check("README.md", in: dir, folder: "")
        // A removal through the cache frees the name.
        try root.unlinkFile(path("README.md"), names: names)
        try names.check("Readme.md", in: dir, folder: "")
        // NFC and NFD of one name collide.
        try root.atomicWrite(
            path("caf\u{E9}"), from: .bytes([1]), mode: 0o644, replacing: false, names: names)
        #expect(throws: SafeFSError.collision(path: "cafe\u{301}", existing: "caf\u{E9}")) {
            try names.check("cafe\u{301}", in: dir, folder: "")
        }
        // A file made by another program after the listing is seen.
        let before = names.listings
        try fx.file("NOTES", "x")
        #expect(throws: SafeFSError.collision(path: "notes", existing: "NOTES")) {
            try names.check("notes", in: dir, folder: "")
        }
        #expect(names.listings == before + 1)
        // New folders go into the cache of their parent.
        _ = try root.makeFolder(path("Src"), names: names)
        #expect(throws: SafeFSError.collision(path: "src", existing: "Src")) {
            try names.check("src", in: dir, folder: "")
        }
        try root.removeFolder(path("Src"), names: names)
        try names.check("src", in: dir, folder: "")
    }

    // MARK: A-10 clone checks

    @Test func sourceWithSetuidIsCopiedNotCloned() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        for mode in [mode_t(0o4755), 0o2755, 0o1755] {
            let source = try PlainSource(fx, "tool", mode: mode)
            let name = "t\(String(mode, radix: 8))"
            let recorder = FaultRecorder()
            let made = try root.atomicWrite(
                path(name), from: .descriptor(source.fd), mode: 0o755, replacing: false,
                fault: recorder.fault)
            #expect(!made.cloned)
            #expect(!recorder.calls.contains(.clone))
            #expect(fx.read(name) == "tool")
            #expect(fx.mode(name) == 0o755)
        }
    }

    /// Another program swaps the clone for its own file between the clone and the open by
    /// name. Without the check its file would be renamed into place.
    @Test func cloneSwappedBeforeTheReopenIsRefused() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        let source = try PlainSource(fx, "agent", mode: 0o644)
        let rootPath = fx.rootPath
        let planted = fx.base + "/planted"
        let swap = FaultPoint { call, _ in
            guard call == .reopen,
                let entries = try? FileManager.default.contentsOfDirectory(atPath: rootPath),
                let temporary = entries.first(where: { $0.hasPrefix(".aviary-tmp-") })
            else { return nil }
            precondition(
                FileManager.default.createFile(atPath: planted, contents: Data("bad!!".utf8)))
            precondition(rename(planted, rootPath + "/" + temporary) == 0)
            return nil
        }
        #expect(throws: SafeFSError.changed(path: "n")) {
            try root.atomicWrite(
                path("n"), from: .descriptor(source.fd), mode: 0o644, replacing: false,
                fault: swap)
        }
        #expect(fx.names().isEmpty)
    }

    // MARK: A-11 setMode

    @Test func setModeRefusesAHardLinkedFile() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "x")
        #expect(link(fx.rootPath + "/f", fx.outside + "/other") == 0)
        let root = try fx.open()
        #expect(throws: SafeFSError.hardLinked(path: "f")) { try root.setMode(path("f"), 0o777) }
        let file = try root.openRegular(path("f"))
        #expect(throws: SafeFSError.hardLinked(path: "f")) { try file.setMode(0o777) }
        var st = stat()
        #expect(lstat(fx.outside + "/other", &st) == 0 && st.st_mode & 0o7777 == 0o644)
    }

    @Test(.enabled(if: getuid() != 0))
    func setModeOfAnUnreadableFileIsAClearError() throws {
        let fx = try SafeFSFixture()
        try fx.file("f", "x")
        precondition(chmod(fx.rootPath + "/f", 0o000) == 0)
        let root = try fx.open()
        #expect(throws: SafeFSError.unreadable(path: "f")) { try root.setMode(path("f"), 0o644) }
        #expect(fx.mode("f") == 0)
        #expect(SafeFSError.unreadable(path: "f").aviaryError.code == .conflict)
        chmod(fx.rootPath + "/f", 0o644)
    }
}
