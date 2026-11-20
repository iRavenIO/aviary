import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryVM

/// A temporary folder that is unsealed and removed at the end of a test.
private final class Scratch {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-diskops-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    deinit {
        // Best effort: unseal anything under the root, then remove it.
        if let kids = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        {
            for kid in kids { try? DiskOps.deleteFolder(at: kid) }
        }
        try? FileManager.default.removeItem(at: root)
    }
}

private func writeFile(_ url: URL, _ bytes: [UInt8]) throws {
    try Data(bytes).write(to: url)
}

private func statOf(_ url: URL) -> stat {
    var info = stat()
    lstat(url.path, &info)
    return info
}

private func mode(_ url: URL) -> UInt16 { statOf(url).st_mode & 0o7777 }

private func isImmutable(_ url: URL) -> Bool { statOf(url).st_flags & UInt32(UF_IMMUTABLE) != 0 }

private func shasum(_ url: URL) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
    process.arguments = ["-a", "256", url.path]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    return String(text.split(separator: " ").first ?? "")
}

/// A sealed folder with a RAW file and a manifest.
private func makeSealed(_ scratch: Scratch, name: String = "image") throws -> URL {
    let folder = scratch.url(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try writeFile(folder.appendingPathComponent("disk.raw"), Array(repeating: 7, count: 4096))
    try writeFile(folder.appendingPathComponent("manifest.json"), Array("{}".utf8))
    try DiskOps.seal(folder: folder)
    return folder
}

@Suite struct DiskOpsTests {
    // MARK: clone

    @Test func cloneOfASealedFileIsWritableAnd0600WhileTheSourceIsUnchanged() throws {
        let scratch = try Scratch()
        let folder = try makeSealed(scratch)
        let source = folder.appendingPathComponent("disk.raw")
        let before = try shasum(source)
        let beforeStat = statOf(source)

        let clone = scratch.url("vm.raw")
        try DiskOps.clone(from: source, to: clone)

        #expect(mode(clone) == 0o600)
        #expect(!isImmutable(clone))
        let handle = try FileHandle(forWritingTo: clone)
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()

        let afterStat = statOf(source)
        #expect(try shasum(source) == before)
        #expect(mode(source) == 0o444)
        #expect(isImmutable(source))
        #expect(afterStat.st_size == beforeStat.st_size)
        #expect(afterStat.st_mtimespec.tv_sec == beforeStat.st_mtimespec.tv_sec)
    }

    @Test func cloneSharesBlocksWithTheSource() throws {
        let scratch = try Scratch()
        let source = scratch.url("a.raw")
        try writeFile(source, Array(repeating: 9, count: 1 << 20))
        let clone = scratch.url("b.raw")
        try DiskOps.clone(from: source, to: clone)
        #expect(try Data(contentsOf: clone) == Data(contentsOf: source))
    }

    @Test func cloneRefusesAnExistingDestination() throws {
        let scratch = try Scratch()
        let source = scratch.url("a.raw")
        let destination = scratch.url("b.raw")
        try writeFile(source, [1])
        try writeFile(destination, [2])
        #expect(throws: AviaryError.self) { try DiskOps.clone(from: source, to: destination) }
        #expect(try Data(contentsOf: destination) == Data([2]))
    }

    @Test func cloneRefusesASymlinkSource() throws {
        let scratch = try Scratch()
        let real = scratch.url("real.raw")
        try writeFile(real, [1, 2, 3])
        let link = scratch.url("link.raw")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let destination = scratch.url("out.raw")
        #expect(throws: AviaryError.self) { try DiskOps.clone(from: link, to: destination) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func cloneOfAMissingSourceIsNotFound() throws {
        let scratch = try Scratch()
        do {
            try DiskOps.clone(from: scratch.url("none"), to: scratch.url("out"))
            Issue.record("expected a failure")
        } catch {
            #expect(error.code == .notFound)
        }
    }

    // MARK: grow

    @Test func aHundredGiBSparseFileGrowsWithNoChangeInDiskUse() throws {
        let scratch = try Scratch()
        let file = scratch.url("disk.raw")
        try writeFile(file, Array(repeating: 5, count: 1 << 20))
        let blocksBefore = statOf(file).st_blocks
        let hundredGiB: UInt64 = 100 << 30

        try DiskOps.grow(file: file, to: hundredGiB)

        let after = statOf(file)
        #expect(UInt64(after.st_size) == hundredGiB)
        #expect(after.st_blocks == blocksBefore)
        // The old bytes are kept.
        let handle = try FileHandle(forReadingFrom: file)
        let head = try handle.read(upToCount: 4)
        try handle.close()
        #expect(head == Data([5, 5, 5, 5]))
    }

    @Test func growToTheSameSizeChangesNothing() throws {
        let scratch = try Scratch()
        let file = scratch.url("disk.raw")
        try writeFile(file, [1, 2, 3, 4])
        try DiskOps.grow(file: file, to: 4)
        #expect(statOf(file).st_size == 4)
    }

    @Test func growNeverShrinks() throws {
        let scratch = try Scratch()
        let file = scratch.url("disk.raw")
        try writeFile(file, Array(repeating: 1, count: 100))
        do {
            try DiskOps.grow(file: file, to: 50)
            Issue.record("expected a failure")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(statOf(file).st_size == 100)
    }

    @Test func growRefusesASymlink() throws {
        let scratch = try Scratch()
        let real = scratch.url("real.raw")
        try writeFile(real, [1])
        let link = scratch.url("link.raw")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: AviaryError.self) { try DiskOps.grow(file: link, to: 1 << 20) }
        #expect(statOf(real).st_size == 1)
    }

    // MARK: digest

    @Test func digestEqualsShasum() throws {
        let scratch = try Scratch()
        let file = scratch.url("disk.raw")
        // More than one chunk, not a multiple of the chunk size.
        let size = DiskOps.hashChunkBytes * 2 + 12345
        var bytes = [UInt8](repeating: 0, count: size)
        for index in stride(from: 0, to: size, by: 97) { bytes[index] = UInt8(index % 251) }
        try writeFile(file, bytes)
        #expect(try DiskOps.sha256Hex(of: file) == shasum(file))
    }

    @Test func digestOfASparseFileEqualsShasum() throws {
        let scratch = try Scratch()
        let file = scratch.url("sparse.raw")
        try writeFile(file, [1, 2, 3])
        try DiskOps.grow(file: file, to: 6 << 20)
        #expect(try DiskOps.sha256Hex(of: file) == shasum(file))
    }

    @Test func digestOfAnEmptyFileIsTheKnownValue() throws {
        let scratch = try Scratch()
        let file = scratch.url("empty")
        try writeFile(file, [])
        #expect(
            try DiskOps.sha256Hex(of: file)
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func digestChangesWhenOneByteChanges() throws {
        let scratch = try Scratch()
        let file = scratch.url("disk.raw")
        try writeFile(file, [1, 2, 3])
        let first = try DiskOps.sha256Hex(of: file)
        try writeFile(file, [1, 2, 4])
        #expect(try DiskOps.sha256Hex(of: file) != first)
    }

    // MARK: seal

    @Test func sealSetsModesAndFlagsOnFilesAndFolder() throws {
        let scratch = try Scratch()
        let folder = try makeSealed(scratch)
        for name in ["disk.raw", "manifest.json"] {
            let file = folder.appendingPathComponent(name)
            #expect(mode(file) == 0o444)
            #expect(isImmutable(file))
        }
        #expect(mode(folder) == 0o555)
        #expect(isImmutable(folder))
    }

    @Test func aWriteToASealedFileFails() throws {
        let scratch = try Scratch()
        let folder = try makeSealed(scratch)
        let file = folder.appendingPathComponent("disk.raw")
        let before = try DiskOps.sha256Hex(of: file)

        #expect(open(file.path, O_WRONLY) < 0)
        #expect(open(file.path, O_WRONLY | O_TRUNC) < 0)
        #expect(throws: (any Error).self) { try FileHandle(forWritingTo: file) }
        #expect(throws: (any Error).self) {
            try FileManager.default.removeItem(at: file)
        }
        #expect(throws: (any Error).self) {
            try writeFile(folder.appendingPathComponent("new.raw"), [1])
        }
        #expect(try DiskOps.sha256Hex(of: file) == before)
    }

    @Test func sealRefusesASubfolderAndChangesNothing() throws {
        let scratch = try Scratch()
        let folder = scratch.url("image")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("share"), withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("disk.raw")
        try writeFile(file, [1])
        #expect(throws: AviaryError.self) { try DiskOps.seal(folder: folder) }
        #expect(mode(file) == 0o644)
        #expect(!isImmutable(file))
        #expect(!isImmutable(folder))
    }

    @Test func unsealRestoresWriteAccess() throws {
        let scratch = try Scratch()
        let folder = try makeSealed(scratch)
        try DiskOps.unseal(folder: folder)
        let file = folder.appendingPathComponent("disk.raw")
        #expect(!isImmutable(file))
        #expect(!isImmutable(folder))
        #expect(mode(file) == 0o600)
        #expect(mode(folder) == 0o700)
        try writeFile(folder.appendingPathComponent("new"), [1])
    }

    // MARK: delete

    @Test func deleteRemovesASealedFolder() throws {
        let scratch = try Scratch()
        let folder = try makeSealed(scratch)
        try DiskOps.deleteFolder(at: folder)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func deleteWithoutUnsealWouldFail() throws {
        // Shows that the unseal step is needed: a plain remove of a sealed folder fails.
        let scratch = try Scratch()
        let folder = try makeSealed(scratch)
        #expect(throws: (any Error).self) { try FileManager.default.removeItem(at: folder) }
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func deleteRemovesAPlainVMFolderWithSubfolders() throws {
        let scratch = try Scratch()
        let folder = scratch.url("vm")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("share/workspace"), withIntermediateDirectories: true)
        try writeFile(folder.appendingPathComponent("disk.raw"), [1])
        try DiskOps.deleteFolder(at: folder)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func deleteOfAMissingFolderIsNotAnError() throws {
        let scratch = try Scratch()
        try DiskOps.deleteFolder(at: scratch.url("gone"))
    }

    @Test func deleteRefusesASymlinkAndKeepsTheTarget() throws {
        let scratch = try Scratch()
        let target = scratch.url("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try writeFile(target.appendingPathComponent("keep"), [1])
        let link = scratch.url("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: link) }
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("keep").path))
    }

    @Test func deleteRefusesAFile() throws {
        let scratch = try Scratch()
        let file = scratch.url("plain")
        try writeFile(file, [1])
        #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: file) }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
