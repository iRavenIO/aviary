import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// Ruling E90: the trim of a saved copy to listed paths. It never follows a link.
@Suite struct FolderTrimTests {
    final class Place {
        let root: String
        init() throws {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                "trim-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            root = url.resolvingSymlinksInPath().path
        }
        deinit {
            chmod(root + "/tree/ro", 0o755)
            try? FileManager.default.removeItem(atPath: root)
        }
        var tree: String { root + "/tree" }
        func put(_ relative: String, _ text: String = "x\n", in base: String? = nil) {
            let full = (base ?? tree) + "/" + relative
            try? FileManager.default.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            precondition(FileManager.default.createFile(atPath: full, contents: Data(text.utf8)))
        }
        func exists(_ relative: String) -> Bool {
            var info = stat()
            return lstat(tree + "/" + relative, &info) == 0
        }
        func trim(_ keep: [String], afterListing: ((String) -> Void)? = nil) throws {
            let fd = open(root, O_RDONLY | O_DIRECTORY)
            precondition(fd >= 0)
            defer { close(fd) }
            try FolderTrim.trim(
                parent: fd, name: "tree", keep: FolderTrim.keepTree(keep),
                afterListing: afterListing)
        }
    }

    @Test func keepsListedPathsAndTheirFolders() throws {
        let p = try Place()
        p.put("a/b/c.txt")
        p.put("a/b/d.txt")
        p.put("a/e.txt")
        p.put("f.txt")
        p.put("kept-folder/inner/x")
        try p.trim(["a/b/c.txt", "kept-folder"])
        #expect(p.exists("a/b/c.txt"))
        #expect(!p.exists("a/b/d.txt"))
        #expect(!p.exists("a/e.txt"))
        #expect(!p.exists("f.txt"))
        #expect(p.exists("kept-folder/inner/x"))
        // Idempotent.
        try p.trim(["a/b/c.txt", "kept-folder"])
        #expect(p.exists("a/b/c.txt"))
    }

    @Test func aStoredBase64PathIsKept() throws {
        let p = try Place()
        p.put("dir/name.txt")
        p.put("dir/other.txt")
        let stored = "/base64:" + Data("dir/name.txt".utf8).base64EncodedString()
        try p.trim([stored])
        #expect(p.exists("dir/name.txt"))
        #expect(!p.exists("dir/other.txt"))
    }

    @Test func aReadOnlyKeptFolderIsTrimmedAndKeepsItsMode() throws {
        let p = try Place()
        p.put("ro/keep")
        p.put("ro/drop")
        #expect(chmod(p.tree + "/ro", 0o555) == 0)
        try p.trim(["ro/keep"])
        #expect(p.exists("ro/keep"))
        #expect(!p.exists("ro/drop"))
        var info = stat()
        #expect(lstat(p.tree + "/ro", &info) == 0)
        #expect(info.st_mode & 0o777 == 0o555)
    }

    /// Security negative test: hostile listed paths are refused before anything goes.
    @Test func hostilePathsAreRefused() throws {
        for hostile in [
            "../x", "a/../../x", "/abs", "a\u{0}b", "", "a//b", ".", "a/./b",
            "/base64:" + Data("../x".utf8).base64EncodedString(), "/base64:!!",
        ] {
            #expect(throws: AviaryError.self, "\(hostile)") {
                _ = try FolderTrim.keepTree([hostile])
            }
        }
    }

    /// Security negative test: a link inside, to a folder or a file outside, is unlinked and
    /// its target stays.
    @Test func linksAreUnlinkedNotFollowed() throws {
        let p = try Place()
        let outside = p.root + "/outside"
        p.put("secret", "keep\n", in: outside)
        p.put("keep")
        #expect(symlink(outside, p.tree + "/dirlink") == 0)
        #expect(symlink(outside + "/secret", p.tree + "/filelink") == 0)
        try p.trim(["keep"])
        #expect(!p.exists("dirlink"))
        #expect(!p.exists("filelink"))
        #expect(
            FileManager.default.contents(atPath: outside + "/secret") == Data("keep\n".utf8))
    }

    /// Security negative test: a file and a kept folder swapped for links after the listing are
    /// not followed: the links go, the targets stay.
    @Test func entriesSwappedForLinksAfterTheListingAreNotFollowed() throws {
        let p = try Place()
        let outside = p.root + "/outside"
        p.put("a", "outside a\n", in: outside)
        p.put("b", "outside b\n", in: outside)
        p.put("victim")
        p.put("keep/a")
        p.put("keep/b")
        try p.trim(["keep/a"]) { folder in
            guard folder.isEmpty else { return }
            unlink(p.tree + "/victim")
            symlink(outside, p.tree + "/victim")
            try? FileManager.default.removeItem(atPath: p.tree + "/keep")
            symlink(outside, p.tree + "/keep")
        }
        #expect(!p.exists("victim"))
        #expect(!p.exists("keep"))
        #expect(FileManager.default.contents(atPath: outside + "/a") == Data("outside a\n".utf8))
        #expect(FileManager.default.contents(atPath: outside + "/b") == Data("outside b\n".utf8))
    }

    /// Security negative test: a trim never starts at a link.
    @Test func aTopLevelLinkIsNotEntered() throws {
        let p = try Place()
        let outside = p.root + "/outside"
        p.put("a", "a\n", in: outside)
        #expect(symlink(outside, p.tree) == 0)
        #expect(throws: (any Error).self) { try p.trim([]) }
        #expect(FileManager.default.contents(atPath: outside + "/a") == Data("a\n".utf8))
    }

    /// Review L7: the key uses full case folding after NFC, so a final sigma matches a capital
    /// sigma and a name spelled another way is kept, not removed.
    @Test func theKeyFoldsCaseFully() {
        let key = { (text: String) in FolderTrim.key(Array(text.utf8)) }
        #expect(key("\u{3C2}") == key("\u{3A3}"))
        #expect(key("Caf\u{E9}") == key("cafe\u{301}"))
        #expect(key("ABC") == key("abc"))
    }

    /// Review L7: a kept file whose row spells it with another case form is not removed.
    @Test func aKeptNameSpelledWithAFinalSigmaStays() throws {
        let p = try Place()
        p.put("\u{3A3}.txt")
        p.put("other")
        try p.trim(["\u{3C2}.txt"])
        #expect(p.exists("\u{3A3}.txt"))
        #expect(!p.exists("other"))
    }
}
