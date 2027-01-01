import Foundation
import Testing

@testable import AviaryWorkspace

@Suite struct GitRemotesTests {
    @Test(arguments: [
        ("git@github.com:me/it.git", true), ("github.com:me/it.git", true),
        ("ssh://git@github.com/me/it", true), ("https://github.com/me/it", false),
        ("/srv/git/it.git", false), ("./a:b", false), ("file:///srv/it", false),
    ])
    func theFormOfAnAddress(url: String, ssh: Bool) {
        #expect(GitRemotes.isSSH(url) == ssh)
    }

    @Test func aProjectAndItsWorktree() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let main = root.appendingPathComponent("main").path
        #expect(!GitRemotes.useSSH(project: main))
        try write(
            "main/.git/config",
            "[core]\n\turl = git@not.a.remote:x\n[remote \"origin\"]\n\turl = https://h/x\n")
        #expect(!GitRemotes.useSSH(project: main))
        try write("main/.git/config", "[remote \"origin\"]\n\tURL = git@github.com:me/x.git\n")
        #expect(GitRemotes.useSSH(project: main))
        try write("main/.git/worktrees/w/commondir", "../..\n")
        try write("w/.git", "gitdir: \(main)/.git/worktrees/w\n")
        #expect(GitRemotes.useSSH(project: root.appendingPathComponent("w").path))
    }
}
