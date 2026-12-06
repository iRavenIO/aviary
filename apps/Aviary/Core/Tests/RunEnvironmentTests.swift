import Foundation
import Testing

@testable import AviaryAppCore

/// The branch reader and the texts of the Environment card (owner's request, 6 December 2026).
@Suite struct RunEnvironmentTests {
    @Test func headTextIsABranchOrACommit() {
        #expect(GitHeadReader.parse("ref: refs/heads/main\n") == .branch("main"))
        #expect(GitHeadReader.parse("ref: refs/heads/feature/x y\n") == .branch("feature/x y"))
        #expect(
            GitHeadReader.parse("9b386581c2d3e4f5a6b7c8d9e0f1a2b3c4d5e6f7\n")
                == .detached("9b38658"))
        #expect(GitHeadReader.parse("ref: refs/heads/") == nil)
        #expect(GitHeadReader.parse("ref: refs/tags/v1") == nil)
        #expect(GitHeadReader.parse("") == nil)
        #expect(GitHeadReader.parse("hello") == nil)
        #expect(GitHeadReader.parse("abc") == nil)
    }

    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    @Test func readsTheFolderOrItsParent() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(GitHeadReader.head(of: root.path) == nil)
        let git = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try "ref: refs/heads/work\n".write(
            to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let sub = root.appendingPathComponent("a/b")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        #expect(GitHeadReader.head(of: root.path) == .branch("work"))
        #expect(GitHeadReader.head(of: sub.path) == .branch("work"))
        #expect(GitHeadReader.head(of: "relative/path") == nil)
    }

    @Test func followsAWorktreeFileOnce() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real/worktrees/w")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try "ref: refs/heads/side\n".write(
            to: real.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let tree = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try "gitdir: \(real.path)\n".write(
            to: tree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(GitHeadReader.head(of: tree.path) == .branch("side"))
        try "gitdir: ../real/worktrees/w\n".write(
            to: tree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(GitHeadReader.head(of: tree.path) == .branch("side"))
        try "nonsense".write(
            to: tree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(GitHeadReader.head(of: tree.path) == nil)
    }

    @Test func aHugeHeadFileIsNotRead() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let git = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        let big = "ref: refs/heads/" + String(repeating: "a", count: GitHeadReader.maxBytes)
        try big.write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        #expect(GitHeadReader.head(of: root.path) == nil)
    }

    @Test func branchWords() {
        #expect(RunEnvironmentText.branchWord(.branch("main")) == "main")
        #expect(RunEnvironmentText.branchWord(.detached("9b38658")) == "9b38658")
        #expect(RunEnvironmentText.branchWord(nil) == "Not a git folder")
        #expect(RunEnvironmentText.detachedNote(.branch("main")) == nil)
        #expect(RunEnvironmentText.detachedNote(.detached("9b38658")) != nil)
    }
}
