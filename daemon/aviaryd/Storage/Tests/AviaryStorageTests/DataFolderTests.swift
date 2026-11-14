import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// A fresh temporary folder standing in for the home folder. Never the real one.
func makeTemporaryHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("aviary-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

func modeOf(_ url: URL) -> mode_t {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return 0 }
    return info.st_mode & 0o7777
}

@Suite struct DataFolderTests {
    @Test func defaultRootUnderInjectedHome() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        #expect(folder.root.path == home.path + "/Library/Application Support/Aviary")
        #expect(folder.root.path.hasPrefix(home.path))
    }

    @Test func createsFoldersWithMode0700() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        #expect(modeOf(folder.root) == 0o700)
        #expect(modeOf(folder.blobs) == 0o700)
        #expect(modeOf(folder.logs) == 0o700)

        var output = ""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/stat")
        process.arguments = ["-f", "%Lp", folder.root.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "700")
    }

    @Test func tightensLooseExistingFolder() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = DataFolder.resolveRoot(home: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        chmod(root.path, 0o755)
        _ = try DataFolder.open(home: home)
        #expect(modeOf(root) == 0o700)
    }

    @Test func storageRootOverrides() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = home.appendingPathComponent("elsewhere/data").path
        let folder = try DataFolder.open(home: home, storageRoot: custom)
        #expect(folder.root.path == custom)
        #expect(modeOf(folder.blobs) == 0o700)
    }

    @Test func tildeAndRelativeRootsUseInjectedHome() throws {
        let home = URL(fileURLWithPath: "/nonexistent-home", isDirectory: true)
        #expect(
            DataFolder.resolveRoot(home: home, storageRoot: "~/x/y").path == "/nonexistent-home/x/y"
        )
        #expect(
            DataFolder.resolveRoot(home: home, storageRoot: "rel").path == "/nonexistent-home/rel")
        #expect(
            DataFolder.resolveRoot(home: home, storageRoot: "").path
                == "/nonexistent-home/Library/Application Support/Aviary")
    }

    @Test func refusesSymbolicLinkRoot() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let real = home.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = home.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        do {
            _ = try DataFolder.open(home: home, storageRoot: link.path)
            Issue.record("a symbolic link root was accepted")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    @Test func refusesSymbolicLinkSubfolder() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = DataFolder.resolveRoot(home: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let elsewhere = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("blobs"), withDestinationURL: elsewhere)
        #expect(throws: AviaryError.self) { try DataFolder.open(home: home) }
    }

    @Test func refusesFileInPlaceOfRoot() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("afile")
        try Data("x".utf8).write(to: file)
        #expect(throws: AviaryError.self) {
            try DataFolder.open(home: home, storageRoot: file.path)
        }
    }

    @Test func openingTwiceIsHarmless() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try DataFolder.open(home: home)
        let second = try DataFolder.open(home: home)
        #expect(first == second)
    }
}
