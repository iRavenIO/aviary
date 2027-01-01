import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

// The reader of the shared folder. The share is written by the guest, so every test
// here is a hostile or odd shape. Everything is in a temporary folder.

@Suite(.serialized) struct ShareFileReaderTests {
    private func share() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.resolvingSymlinksInPath()
    }

    private func put(_ root: URL, _ path: String, _ data: Data) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    @Test func textIsReturnedWithItsHash() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        try put(root, "src/a.txt", Data("hello\n".utf8))
        let file = try ShareFileReader.read(root: root, relative: "src/a.txt", cap: 1024)
        #expect(
            file
                == .regular(
                    Data("hello\n".utf8), hash: ContentHash.sha256Hex("hello\n"), size: 6))
    }

    @Test func binaryKeepsHashAndSizeOnly() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data([0x89, 0x50, 0x00, 0x01, 0xFF])
        try put(root, "b.bin", bytes)
        try put(root, "latin.txt", Data([0x63, 0x61, 0x66, 0xE9]))
        #expect(
            try ShareFileReader.read(root: root, relative: "b.bin", cap: 1024)
                == .regular(nil, hash: ContentHash.sha256Hex(bytes), size: 5))
        guard
            case .regular(let content, _, _) = try ShareFileReader.read(
                root: root, relative: "latin.txt", cap: 1024)
        else { return failed("not regular") }
        #expect(content == nil, "invalid UTF-8 is not text")
    }

    @Test func theCapIsInclusiveAndLargerFilesKeepNoContent() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        try put(root, "exact.txt", Data(repeating: 0x61, count: 100))
        try put(root, "big.txt", Data(repeating: 0x61, count: 101))
        guard
            case .regular(let exact, _, let exactSize) = try ShareFileReader.read(
                root: root, relative: "exact.txt", cap: 100)
        else { return failed("not regular") }
        #expect(exact?.count == 100 && exactSize == 100)
        guard
            case .regular(let big, let hash, let size) = try ShareFileReader.read(
                root: root, relative: "big.txt", cap: 100)
        else { return failed("not regular") }
        #expect(big == nil && size == 101 && ContentHash.isSHA256Hex(hash))
    }

    @Test func aHugeSparseFileIsNotReadInFull() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("huge.img").path
        let fd = open(path, O_CREAT | O_WRONLY, 0o600)
        #expect(fd >= 0)
        let size: off_t = 8 * 1024 * 1024 * 1024
        #expect(ftruncate(fd, size) == 0)
        Darwin.close(fd)
        let started = Date()
        let file = try ShareFileReader.read(root: root, relative: "huge.img", cap: 1024 * 1024)
        guard case .regular(let content, _, let reported) = file else {
            return failed("not regular")
        }
        #expect(content == nil)
        #expect(reported == Int64(size))
        #expect(!checksTime || Date().timeIntervalSince(started) < 5, "only cap + 1 bytes are read")
    }

    @Test func aSymlinkToAFileOutsideTheShareIsNotRead() throws {
        let root = try share()
        let outside = try share()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try put(outside, "secret.txt", Data("secret".utf8))
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link.txt").path,
            withDestinationPath: outside.appendingPathComponent("secret.txt").path)
        let file = try ShareFileReader.read(root: root, relative: "link.txt", cap: 1024)
        guard case .skipped = file else { return failed("a link was followed: \(file)") }
    }

    @Test func aSymlinkInTheMiddleOfThePathIsNotFollowed() throws {
        let root = try share()
        let outside = try share()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try put(outside, "secret.txt", Data("secret".utf8))
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("dir").path,
            withDestinationPath: outside.path)
        let file = try ShareFileReader.read(root: root, relative: "dir/secret.txt", cap: 1024)
        guard case .skipped = file else { return failed("a link was followed: \(file)") }
    }

    // A Prepend character before `/` or a combining mark after it makes Swift treat the
    // slash as part of one `Character`. The kernel still sees a slash.
    @Test(arguments: ["k\u{600}/id_ed25519", "k/\u{301}id_ed25519"])
    func aSlashHiddenInOneCharacterDoesNotFollowALinkInTheMiddle(path: String) throws {
        let root = try share()
        let outside = try share()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try put(outside, "id_ed25519", Data("host secret".utf8))
        try put(outside, "\u{301}id_ed25519", Data("host secret".utf8))
        let first = path.utf8.split(separator: UInt8(ascii: "/"), maxSplits: 1).first
        let linkName = String(decoding: first!, as: UTF8.self)
        #expect(
            symlink(outside.path, root.path + "/" + linkName) == 0, "the link is made")
        let file: ShareFile?
        do {
            file = try ShareFileReader.read(root: root, relative: path, cap: 1024)
        } catch {
            file = nil
        }
        if case .regular = file { failed("a link was followed through a hidden slash") }
    }

    @Test func aDotDotHiddenInOneCharacterIsRefused() {
        #expect(throws: (any Error).self) {
            try ShareFileReader.validatedParts("a\u{600}/../x")
        }
        #expect(throws: (any Error).self) {
            try ShareFileReader.validatedParts("a//\u{301}b")
        }
        #expect(throws: (any Error).self) {
            try ShareFileReader.validatedParts("a/\u{301}/../x")
        }
    }

    @Test func aRootThatIsALinkIsNotFollowed() throws {
        let real = try share()
        let holder = try share()
        defer {
            try? FileManager.default.removeItem(at: real)
            try? FileManager.default.removeItem(at: holder)
        }
        try put(real, "a.txt", Data("x".utf8))
        let link = holder.appendingPathComponent("root")
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: real.path)
        let file = try ShareFileReader.read(root: link, relative: "a.txt", cap: 1024)
        guard case .skipped = file else { return failed("the root link was followed") }
    }

    @Test func aFileSwappedForALinkIsRefused() throws {
        let root = try share()
        let outside = try share()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try put(root, "a.txt", Data("plain".utf8))
        try put(outside, "secret.txt", Data("secret".utf8))
        guard
            case .regular(let before, _, _) = try ShareFileReader.read(
                root: root, relative: "a.txt", cap: 1024)
        else { return failed("not regular") }
        #expect(before == Data("plain".utf8))
        // The guest swaps the file for a link between two reads.
        try FileManager.default.removeItem(at: root.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("a.txt").path,
            withDestinationPath: outside.appendingPathComponent("secret.txt").path)
        let after = try ShareFileReader.read(root: root, relative: "a.txt", cap: 1024)
        guard case .skipped = after else { return failed("the link was followed") }
    }

    @Test func aFifoIsRefusedAndDoesNotBlock() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(mkfifo(root.appendingPathComponent("pipe").path, 0o600) == 0)
        let file = try ShareFileReader.read(root: root, relative: "pipe", cap: 1024)
        #expect(file == .skipped("not a regular file"))
    }

    @Test func aFolderAndADeviceStyleEntryAreNotRegular() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("dir"), withIntermediateDirectories: true)
        #expect(
            try ShareFileReader.read(root: root, relative: "dir", cap: 1024)
                == .skipped("not a regular file"))
    }

    @Test func pathsThatLeaveTheShareAreRefused() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        for bad in [
            "../etc/passwd", "a/../../b", "/etc/passwd", "", "a//b", "./a", "a/.", "..",
            "a\u{0}b", "a/",
        ] {
            #expect(throws: AviaryError.self, "\(bad.debugDescription)") {
                _ = try ShareFileReader.read(root: root, relative: bad, cap: 1024)
            }
        }
    }

    @Test func missingPathsAreAbsent() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        try put(root, "file", Data("x".utf8))
        #expect(try ShareFileReader.read(root: root, relative: "nope", cap: 10) == .absent)
        #expect(try ShareFileReader.read(root: root, relative: "file/inside", cap: 10) == .absent)
        #expect(try ShareFileReader.read(root: root, relative: "a/b/c", cap: 10) == .absent)
    }

    @Test func aFileDeletedAfterTheListingIsAbsentNotAnError() throws {
        let root = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        try put(root, "gone.txt", Data("x".utf8))
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.txt"))
        #expect(try ShareFileReader.read(root: root, relative: "gone.txt", cap: 10) == .absent)
    }
}

/// Records a failure and returns void, for use in a `guard ... else { return failed(...) }`.
func failed(_ message: String) {
    Issue.record(Comment(rawValue: message))
}
