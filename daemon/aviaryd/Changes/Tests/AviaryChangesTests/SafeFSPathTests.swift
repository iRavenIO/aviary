import AviaryTestSupport
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

@Suite struct SafeFSPathTests {
    // MARK: RelativePath

    @Test(arguments: [
        "", "/a", "/", "a/../b", "..", ".", "a/./b", "a/..", "./a", "a//b", "a/", "a\u{0}b",
        String(repeating: "x", count: 256), "a/" + String(repeating: "y", count: 256),
        String(repeating: "abcdefg/", count: 512) + "z",
    ])
    func relativePathRefuses(_ text: String) {
        #expect(throws: SafeFSError.self) { try RelativePath(text) }
    }

    @Test func relativePathAccepts() throws {
        let long = String(repeating: "x", count: 255)
        #expect(try RelativePath(long).parts == [long])
        let p = try RelativePath("src/a b/..x/.env")
        #expect(p.parts == ["src", "a b", "..x", ".env"])
        #expect(p.name == ".env")
        #expect(Array(p.folderParts) == ["src", "a b", "..x"])
        // 4096 bytes in total is the limit itself.
        let atLimit = String(repeating: "a/", count: 2047) + "bc"
        #expect(atLimit.utf8.count == 4096)
        #expect(try RelativePath(atLimit).parts.count == 2048)
        #expect(throws: SafeFSError.self) { try RelativePath(atLimit + "d") }
    }

    // MARK: Root identity

    @Test func rootOpensWithTheRecordedIdentity() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        #expect(root.identity == SafeFSFixture.identity(of: fx.rootPath))
    }

    @Test func rootReplacedAtTheSamePathRefuses() throws {
        let fx = try SafeFSFixture()
        let recorded = SafeFSFixture.identity(of: fx.rootPath)
        #expect(rename(fx.rootPath, fx.base + "/moved") == 0)
        try FileManager.default.createDirectory(
            atPath: fx.rootPath, withIntermediateDirectories: false)
        #expect(throws: SafeFSError.rootReplaced) {
            try ProjectRoot(path: fx.rootPath, expected: recorded, forbidden: [])
        }
    }

    @Test func rootThatIsALinkRefuses() throws {
        let fx = try SafeFSFixture()
        let recorded = SafeFSFixture.identity(of: fx.rootPath)
        let link = fx.base + "/link"
        #expect(symlink(fx.rootPath, link) == 0)
        // macOS answers ELOOP or ENOTDIR for O_NOFOLLOW | O_DIRECTORY on a link.
        let error = #expect(throws: SafeFSError.self) {
            try ProjectRoot(path: link, expected: recorded, forbidden: [])
        }
        #expect(
            error == .rootUnavailable(path: link, errno: ELOOP)
                || error == .rootUnavailable(path: link, errno: ENOTDIR))
    }

    @Test func forbiddenRootIdentityRefuses() throws {
        let fx = try SafeFSFixture()
        let id = SafeFSFixture.identity(of: fx.rootPath)
        let other = SafeFSFixture.identity(of: fx.outside)
        #expect(throws: SafeFSError.forbidden(part: fx.rootPath)) {
            try ProjectRoot(path: fx.rootPath, expected: id, forbidden: [other, id])
        }
    }

    @Test func forbiddenFolderBelowTheRootRefusesTheWalk() throws {
        let fx = try SafeFSFixture()
        try fx.folder("a/data")
        let data = SafeFSFixture.identity(of: fx.rootPath + "/a/data")
        let root = try fx.open(forbidden: [data])
        #expect(throws: SafeFSError.forbidden(part: "a/data")) {
            try root.atomicWrite(
                path("a/data/x"), from: .bytes([1]), mode: 0o644, replacing: false)
        }
        #expect(fx.names("a/data").isEmpty)
    }

    // MARK: Parent walk

    @Test func symlinkAsAMiddlePartRefusesAndWritesNothingOutside() throws {
        let fx = try SafeFSFixture()
        #expect(symlink(fx.outside, fx.rootPath + "/link") == 0)
        try fx.file("victim", "old", in: fx.outside)
        let root = try fx.open()
        #expect(throws: SafeFSError.symlink(part: "link")) {
            try root.atomicWrite(path("link/new"), from: .bytes([1]), mode: 0o644, replacing: false)
        }
        #expect(throws: SafeFSError.symlink(part: "link")) {
            try root.atomicWrite(
                path("link/victim"), from: .bytes(Array("new".utf8)), mode: 0o644, replacing: true)
        }
        #expect(throws: SafeFSError.symlink(part: "link")) { try root.entry(path("link/victim")) }
        #expect(throws: SafeFSError.symlink(part: "link")) {
            try root.openRegular(path("link/victim"))
        }
        #expect(throws: SafeFSError.symlink(part: "link")) {
            try root.unlinkFile(path("link/victim"))
        }
        #expect(throws: SafeFSError.symlink(part: "link")) {
            try root.makeParentFolders(of: path("link/deeper/x"))
        }
        #expect(fx.read("victim", in: fx.outside) == "old")
        #expect(FileManager.default.fileExists(atPath: fx.outside + "/new") == false)
        #expect(FileManager.default.fileExists(atPath: fx.outside + "/deeper") == false)
    }

    @Test func symlinkDeeperInThePathIsNamed() throws {
        let fx = try SafeFSFixture()
        try fx.folder("a/b")
        #expect(symlink(fx.outside, fx.rootPath + "/a/b/c") == 0)
        let root = try fx.open()
        #expect(throws: SafeFSError.symlink(part: "a/b/c")) {
            try root.atomicWrite(
                path("a/b/c/d/e"), from: .bytes([1]), mode: 0o644, replacing: false)
        }
    }

    @Test func symlinkAsTheLastPartIsNeverFollowed() throws {
        let fx = try SafeFSFixture()
        try fx.file("target", "outside", in: fx.outside)
        chmod(fx.outside + "/target", 0o644)
        #expect(symlink(fx.outside + "/target", fx.rootPath + "/f") == 0)
        let root = try fx.open()
        #expect(try root.entry(path("f")) == .other)
        #expect(throws: SafeFSError.symlink(part: "f")) { try root.openRegular(path("f")) }
        #expect(throws: SafeFSError.symlink(part: "f")) { try root.sha256(path("f")) }
        #expect(throws: SafeFSError.symlink(part: "f")) {
            try root.atomicWrite(path("f"), from: .bytes([1]), mode: 0o755, replacing: true)
        }
        #expect(throws: SafeFSError.symlink(part: "f")) { try root.setMode(path("f"), 0o777) }
        #expect(throws: SafeFSError.symlink(part: "f")) { try root.unlinkFile(path("f")) }
        #expect(throws: SafeFSError.symlink(part: "f")) {
            try root.copyOut(path("f"), toFolder: fx.base, as: "copy")
        }
        #expect(fx.read("target", in: fx.outside) == "outside")
        var st = stat()
        #expect(lstat(fx.outside + "/target", &st) == 0 && st.st_mode & 0o7777 == 0o644)
        #expect(lstat(fx.rootPath + "/f", &st) == 0 && st.st_mode & S_IFMT == S_IFLNK)
    }

    @Test func fileAsAMiddlePartRefuses() throws {
        let fx = try SafeFSFixture()
        try fx.file("plain", "x")
        let root = try fx.open()
        #expect(throws: SafeFSError.notAFolder(part: "plain")) { try root.entry(path("plain/x")) }
        #expect(throws: SafeFSError.notAFolder(part: "plain")) {
            try root.makeParentFolders(of: path("plain/a/b"))
        }
    }

    @Test func missingParentIsAbsentForStatAndMissingForOpen() throws {
        let fx = try SafeFSFixture()
        let root = try fx.open()
        #expect(try root.entry(path("no/such/file")) == .absent)
        #expect(throws: SafeFSError.missing(part: "no")) { try root.openRegular(path("no/file")) }
        #expect(throws: SafeFSError.missing(part: "no")) {
            try root.atomicWrite(path("no/file"), from: .bytes([1]), mode: 0o644, replacing: false)
        }
    }

    @Test func makeParentFoldersReportsWhatItCreated() throws {
        let fx = try SafeFSFixture()
        try fx.folder("a")
        let root = try fx.open()
        let made = try root.makeParentFolders(of: path("a/b/c/file"))
        #expect(made.map(\.description) == ["a/b", "a/b/c"])
        #expect(fx.mode("a/b") == 0o755 && fx.mode("a/b/c") == 0o755)
        #expect(try root.makeParentFolders(of: path("a/b/c/file")).isEmpty)
        #expect(try root.makeFolder(path("a/b/c/d")).map(\.description) == ["a/b/c/d"])
    }

    // MARK: Collisions

    @Test func caseCollisionRefusesANewName() throws {
        let fx = try SafeFSFixture()
        try fx.file("README.md", "mine")
        let root = try fx.open()
        for replacing in [false, true] {
            #expect(throws: SafeFSError.collision(path: "Readme.md", existing: "README.md")) {
                try root.atomicWrite(
                    path("Readme.md"), from: .bytes(Array("agent".utf8)), mode: 0o644,
                    replacing: replacing)
            }
        }
        #expect(fx.read("README.md") == "mine")
        #expect(fx.names() == [Array("README.md".utf8)])
        #expect(throws: SafeFSError.collision(path: "Readme.md", existing: "README.md")) {
            try root.unlinkFile(path("Readme.md"))
        }
        #expect(throws: SafeFSError.collision(path: "Readme.md", existing: "README.md")) {
            try root.setMode(path("Readme.md"), 0o755)
        }
        #expect(fx.read("README.md") == "mine")
        // The exact name is no collision.
        try root.atomicWrite(
            path("README.md"), from: .bytes(Array("agent".utf8)), mode: 0o644, replacing: true)
        #expect(fx.read("README.md") == "agent")
    }

    @Test func unicodeNormalisationCollisionRefuses() throws {
        let fx = try SafeFSFixture()
        let nfc = "caf\u{E9}.txt"
        let nfd = "cafe\u{301}.txt"
        #expect(Array(nfc.utf8) != Array(nfd.utf8))
        try fx.file(nfc, "mine")
        let root = try fx.open()
        #expect(throws: SafeFSError.collision(path: nfd, existing: nfc)) {
            try root.atomicWrite(path(nfd), from: .bytes([1]), mode: 0o644, replacing: true)
        }
        #expect(fx.names() == [Array(nfc.utf8)])
        #expect(fx.read(nfc) == "mine")
    }

    @Test func caseCollisionOnAFolderPartRefuses() throws {
        let fx = try SafeFSFixture()
        try fx.folder("src")
        let root = try fx.open()
        #expect(throws: SafeFSError.collision(path: "Src", existing: "src")) {
            try root.makeParentFolders(of: path("Src/x"))
        }
        #expect(throws: SafeFSError.collision(path: "Src", existing: "src")) {
            try root.atomicWrite(path("Src/x"), from: .bytes([1]), mode: 0o644, replacing: false)
        }
        #expect(fx.names("src").isEmpty)
    }

    @Test func nameKeyFoldsCaseAndNormalisation() {
        #expect(NameKey("Readme.md") == NameKey("README.md"))
        #expect(NameKey("Caf\u{E9}") == NameKey("cafe\u{301}"))
        #expect(NameKey("a.txt") != NameKey("b.txt"))
    }

    // MARK: Stat and open

    @Test func entryReportsRegularFilesWithModeAndSize() throws {
        let fx = try SafeFSFixture()
        try fx.folder("d")
        try fx.file("d/f", "12345")
        chmod(fx.rootPath + "/d/f", 0o750)
        let root = try fx.open()
        #expect(try root.entry(path("d/f")) == .regular(size: 5, mode: 0o750))
        #expect(try root.entry(path("d")) == .other)
        #expect(try root.entry(path("d/none")) == .absent)
    }

    @Test func fifoAtTheTargetIsRefusedWithoutBlocking() throws {
        let fx = try SafeFSFixture()
        #expect(mkfifo(fx.rootPath + "/pipe", 0o644) == 0)
        let root = try fx.open()
        let start = Date()
        #expect(try root.entry(path("pipe")) == .other)
        #expect(throws: SafeFSError.notRegular(path: "pipe")) { try root.openRegular(path("pipe")) }
        #expect(throws: SafeFSError.notRegular(path: "pipe")) {
            try root.atomicWrite(path("pipe"), from: .bytes([1]), mode: 0o644, replacing: true)
        }
        #expect(throws: SafeFSError.notRegular(path: "pipe")) { try root.unlinkFile(path("pipe")) }
        #expect(throws: SafeFSError.notRegular(path: "pipe")) {
            try root.copyOut(path("pipe"), toFolder: fx.outside, as: "copy")
        }
        #expect(throws: SafeFSError.notAFolder(part: "pipe")) { try root.entry(path("pipe/x")) }
        #expect(!checksTime || Date().timeIntervalSince(start) < 5)
    }

    @Test func folderIsNotARegularFile() throws {
        let fx = try SafeFSFixture()
        try fx.folder("d")
        let root = try fx.open()
        #expect(throws: SafeFSError.notRegular(path: "d")) { try root.openRegular(path("d")) }
        #expect(throws: SafeFSError.notRegular(path: "d")) { try root.unlinkFile(path("d")) }
    }

    @Test func sha256StreamsTheContent() throws {
        let fx = try SafeFSFixture()
        try fx.file("abc", "abc")
        let big = [UInt8](repeating: 0x61, count: (1 << 20) * 2 + 3)
        try Data(big).write(to: URL(fileURLWithPath: fx.rootPath + "/big"))
        let root = try fx.open()
        #expect(
            try root.sha256(path("abc"))
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(try root.sha256(path("big")).count == 64)
        #expect(try root.openRegular(path("big")).size == Int64(big.count))
    }
}
