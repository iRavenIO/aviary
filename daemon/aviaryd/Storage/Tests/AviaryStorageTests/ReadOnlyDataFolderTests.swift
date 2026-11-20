import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// Every path under `root` with its mode, so a test can see that nothing was created or changed.
private func tree(_ root: URL) -> [String: mode_t] {
    var result: [String: mode_t] = [:]
    var info = stat()
    if lstat(root.path, &info) == 0 { result["."] = info.st_mode }
    for path in (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? [] {
        if lstat(root.appendingPathComponent(path).path, &info) == 0 {
            result[path] = info.st_mode
        }
    }
    return result
}

/// `DataFolder.openReadOnly` and `BlobReader`: the read side the CLI uses (ruling Q2).
@Suite struct ReadOnlyDataFolderTests {
    @Test func aMissingFolderIsNilAndStaysMissing() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent("data", isDirectory: true)
        #expect(try DataFolder.openReadOnly(root: root) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func anEmptyFolderGetsNoSubfoldersAndKeepsItsMode() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        chmod(root.path, 0o755)
        let before = tree(root)
        let folder = try #require(try DataFolder.openReadOnly(root: root))
        #expect(folder.root.path == root.path)
        #expect(throws: AviaryError.self) { try BlobReader(folder: folder).get(hash: hash("x")) }
        #expect(tree(root) == before, "nothing created, no mode tightened")
        #expect(modeOf(root) == 0o755)
    }

    @Test func aBlobReadsBackAndTheReadChangesNothing() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let written = try DataFolder.open(home: home)
        let data = Data("a build log\n".utf8)
        let stored = try BlobStore(folder: written).put(data)
        let before = tree(written.root)

        let folder = try #require(try DataFolder.openReadOnly(root: written.root))
        let reader = BlobReader(folder: folder)
        #expect(try reader.get(hash: stored) == data)
        #expect(try reader.contains(hash: stored))
        #expect(
            try reader.path(forHash: stored) == BlobStore(folder: written).path(forHash: stored))
        do {
            _ = try reader.get(hash: hash("missing"))
            Issue.record("a missing blob was read")
        } catch let error as AviaryError {
            #expect(error.code == .notFound)
        }
        #expect(tree(written.root) == before)
    }

    @Test func aDamagedBlobIsAnInternalError() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let written = try DataFolder.open(home: home)
        let stored = try BlobStore(folder: written).put(Data("text".utf8))
        try Data("not lz4".utf8).write(to: BlobStore(folder: written).path(forHash: stored))
        let reader = BlobReader(
            folder: try #require(try DataFolder.openReadOnly(root: written.root)))
        do {
            _ = try reader.get(hash: stored)
            Issue.record("a damaged blob was read")
        } catch let error as AviaryError {
            #expect(error.code == .internal)
            #expect(error.message.contains("damaged"))
        }
    }

    @Test func aSymbolicLinkOrAFileInPlaceOfTheRootIsRefused() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let target = home.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let link = home.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: AviaryError.self) { try DataFolder.openReadOnly(root: link) }
        let file = home.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(throws: AviaryError.self) { try DataFolder.openReadOnly(root: file) }
    }

    private func hash(_ text: String) -> String { ContentHash.sha256Hex(Data(text.utf8)) }
}
