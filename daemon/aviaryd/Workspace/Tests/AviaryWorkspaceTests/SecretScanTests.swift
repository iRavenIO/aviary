import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// Spec 9.12 step 3: the secret list of a Direct mount root (shared folder plan, W2).
@Suite struct SecretScanTests {
    final class Tree {
        let root: URL
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-secrets-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func put(_ path: String, _ text: String = "x") throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func scan(_ scanner: SecretScan = SecretScan()) -> SecretScan.Result {
            let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            defer { close(fd) }
            return scanner.scan(root: fd)
        }
    }

    @Test func secretLookingFilesAreListedAndNothingElse() throws {
        let tree = try Tree()
        try tree.put(".env")
        try tree.put("config/id_rsa")
        try tree.put("src/main.swift")
        try tree.put("README.md")
        let result = tree.scan()
        #expect(result.paths == [".env", "config/id_rsa"])
        #expect(result.count == 2)
        #expect(result.summary?.hasPrefix("2 secret-looking files readable") == true)
    }

    @Test func aLinkIsNotFollowed() throws {
        let tree = try Tree()
        let outside = try Tree()
        try outside.put(".env")
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("linked"), withDestinationURL: outside.root)
        #expect(tree.scan().paths.isEmpty)
    }

    @Test func aGitRemoteWithAPasswordIsListed() throws {
        let tree = try Tree()
        try tree.put(
            ".git/config",
            "[remote \"origin\"]\n\turl = https://user:s3cret@example.com/r.git\n")
        #expect(tree.scan().paths == [".git/config"])
        let clean = try Tree()
        try clean.put(".git/config", "[remote \"origin\"]\n\turl = git@example.com:r.git\n")
        #expect(clean.scan().paths.isEmpty)
    }

    @Test func theScanStopsAtItsLimitAndSaysSo() throws {
        let tree = try Tree()
        for index in 0..<20 { try tree.put("f\(index).txt") }
        try tree.put("z/.env")
        let result = tree.scan(SecretScan(maxEntries: 5))
        #expect(result.incomplete)
        #expect(result.summary?.contains("stopped early") == true)
    }

    @Test func noMoreThanFiftyPathsAreKept() throws {
        let tree = try Tree()
        for index in 0..<60 { try tree.put("k\(index)/.env") }
        let result = tree.scan()
        #expect(result.count == 60)
        #expect(result.paths.count == SecretScan.maxListed)
    }
}
