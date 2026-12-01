import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

@Suite struct GitCleanupTests {
    private func clean(_ text: String) -> (text: String, removed: [String])? {
        GitCleanup.cleanConfig(text)
    }

    private func run(_ tree: TempTree) throws -> GitCleanup.Result {
        let fd = tree.descriptor()
        defer { close(fd) }
        return try GitCleanup().run(on: fd)
    }

    private let benign = """
        [core]
        \trepositoryformatversion = 0
        \tbare = false
        [remote "origin"]
        \turl = git@github.com:me/repo.git
        \tfetch = +refs/heads/*:refs/remotes/origin/*
        [branch "main"]
        \tremote = origin
        # a comment
        """

    @Test func benignConfigurationIsKeptByteForByte() throws {
        let result = try #require(clean(benign + "\n"))
        #expect(result.text == benign + "\n")
        #expect(result.removed.isEmpty)
    }

    @Test func eachRemovedKey() throws {
        let cases: [(String, String)] = [
            ("[core]\n\tfsmonitor = /tmp/evil\n", "fsmonitor"),
            ("[core]\n\tsshCommand = ssh -i /x\n", "sshcommand"),
            ("[core]\n\thooksPath = /tmp/hooks\n", "hookspath"),
            ("[credential]\n\thelper = store\n", "helper"),
            ("[credential \"https://github.com\"]\n\thelper = osxkeychain\n", "credential"),
            ("[include]\n\tpath = /Users/x/.gitconfig\n", "include"),
            ("[includeIf \"gitdir:~/work/\"]\n\tpath = ~/work.gitconfig\n", "includeif"),
        ]
        for (text, marker) in cases {
            let result = try #require(
                clean("[core]\n\tbare = false\n" + text + "[user]\n\tname = me\n"))
            #expect(!result.text.lowercased().contains(marker), "\(text)")
            #expect(result.text.contains("bare = false"))
            #expect(result.text.contains("name = me"))
            #expect(!result.removed.isEmpty)
        }
    }

    @Test func keyAndSectionNamesAreCaseInsensitive() throws {
        let result = try #require(
            clean(
                "[CORE]\n\tFsMonitor = x\n\tSSHCOMMAND = y\n[Credential]\n\tHelper = z\n[INCLUDEIF \"a\"]\n\tpath = p\n"
            ))
        let lower = result.text.lowercased()
        for word in ["fsmonitor", "sshcommand", "helper", "path", "credential", "includeif"] {
            #expect(!lower.contains(word), "\(word)")
        }
    }

    @Test func inlineKeysAfterAHeaderAreRemoved() throws {
        let result = try #require(clean("[core] fsmonitor = evil\n[core] bare = false\n"))
        #expect(!result.text.contains("evil"))
        #expect(result.text.contains("bare = false"))
    }

    @Test func aValueContinuedOverLinesIsRemovedWhole() throws {
        let result = try #require(
            clean("[core]\n\tsshCommand = ssh \\\n\t  -i /evil\n\tbare = false\n"))
        #expect(!result.text.contains("evil"))
        #expect(result.text.contains("bare = false"))
    }

    @Test func aKeyInsideAQuotedValueDoesNotConfuseTheParser() throws {
        let result = try #require(
            clean("[alias]\n\tx = \"; fsmonitor = kept as text\"\n[core]\n\tfsmonitor = evil\n"))
        #expect(result.text.contains("kept as text"))
        #expect(!result.text.contains("evil"))
    }

    @Test func passwordsInRemoteURLsAreStripped() throws {
        let result = try #require(
            clean(
                """
                [remote "a"]
                \turl = https://me:hunter2@github.com/me/repo.git
                [remote "b"]
                \turl = https://ghp_token123@github.com/me/repo.git
                \tpushurl = ssh://git:pw@host/me/repo.git
                [remote "c"]
                \turl = https://github.com/me/repo.git
                \turl = git@github.com:me/repo.git
                [url "https://tok@github.com/"]
                \tinsteadOf = gh:
                [url "https://github.com/"]
                \tinsteadOf = https://user:pw@github.com/
                """))
        let text = result.text
        for secret in ["hunter2", "ghp_token123", ":pw@", "pw@", "tok@"] {
            #expect(!text.contains(secret), "\(secret)")
        }
        #expect(text.contains("url = https://github.com/me/repo.git"))
        #expect(text.contains("pushurl = ssh://git@host/me/repo.git"))
        #expect(text.contains("url = git@github.com:me/repo.git"))
        #expect(text.contains("insteadOf = https://github.com/"))
    }

    @Test func stripPasswordCases() {
        #expect(GitCleanup.stripPassword(fromURL: "https://u:p@h/x@y") == "https://h/x@y")
        #expect(GitCleanup.stripPassword(fromURL: "ssh://git@h/x") == "ssh://git@h/x")
        #expect(GitCleanup.stripPassword(fromURL: "ssh://git:p@h:22/x") == "ssh://git@h:22/x")
        #expect(GitCleanup.stripPassword(fromURL: "/local/path") == "/local/path")
        #expect(GitCleanup.stripPassword(fromURL: "git@h:me/r.git") == "git@h:me/r.git")
    }

    @Test func aConfigurationThatCannotBeReadWithCertaintyIsRefused() {
        #expect(clean("[core\n\tfsmonitor = x\n") == nil)
        #expect(clean("[core]\n\tx = \"unterminated\n") == nil)
        #expect(clean("[core]\n\tx = \\q\n") == nil)
        #expect(clean("[core]\n= nothing\n") == nil)
    }

    // MARK: On a tree

    @Test func cleansConfigNestedConfigAndHooks() throws {
        let tree = try TempTree()
        let evil =
            "[core]\n\tfsmonitor = evil\n[credential]\n\thelper = store\n[remote \"o\"]\n\turl = https://u:pw@h/r\n"
        try tree.write(".git/config", evil)
        try tree.write(".git/modules/sub/config", evil)
        try tree.write(".git/modules/sub/modules/deep/config", evil)
        try tree.write(".git/worktrees/w/config.worktree", evil)
        try tree.write(".git/hooks/pre-commit", "#!/bin/sh\nexit 0\n", mode: 0o755)
        try tree.write(".git/modules/sub/hooks/post-checkout", "x", mode: 0o755)
        try tree.write(".git/HEAD", "ref: refs/heads/main\n")
        try tree.write(".git/objects/ab/cdef", "object")
        let result = try run(tree)
        #expect(result.gitData == .folder)
        #expect(result.configsCleaned.count == 4)
        for path in [
            ".git/config", ".git/modules/sub/config", ".git/modules/sub/modules/deep/config",
            ".git/worktrees/w/config.worktree",
        ] {
            let text = try #require(tree.read(path))
            #expect(
                !text.contains("evil") && !text.contains("store") && !text.contains("pw@"),
                Comment(rawValue: path))
            #expect(text.contains("url = https://h/r"))
        }
        #expect(tree.names(".git/hooks").isEmpty)
        #expect(tree.names(".git/modules/sub/hooks").isEmpty)
        #expect(tree.isFolder(".git/hooks"))
        #expect(result.hooksEmptied.sorted() == [".git/hooks", ".git/modules/sub/hooks"])
        #expect(tree.read(".git/HEAD") == "ref: refs/heads/main\n")
        #expect(tree.read(".git/objects/ab/cdef") == "object")
    }

    @Test func anUnreadableConfigurationIsEmptied() throws {
        let tree = try TempTree()
        try tree.write(".git/config", "[core\n\tfsmonitor = evil\n")
        let result = try run(tree)
        #expect(result.configsEmptied == [".git/config"])
        #expect(tree.read(".git/config") == "")
    }

    @Test func gitAsAFileGivesNoGitData() throws {
        let tree = try TempTree()
        try tree.write(".git", "gitdir: /Users/someone/main/.git/worktrees/w\n")
        try tree.write("src/a", "x")
        let result = try run(tree)
        #expect(result.gitData == .removed)
        #expect(!tree.exists(".git"))
        #expect(tree.exists("src/a"))
    }

    @Test func noGitIsReportedAsNone() throws {
        let tree = try TempTree()
        #expect(try run(tree).gitData == GitCleanup.GitData.none)
    }

    // MARK: Negative tests: links under .git are never followed

    @Test func gitAsALinkIsRemovedAndItsTargetIsLeftAlone() throws {
        let outside = try TempTree("outside")
        try outside.write("config", "[core]\n\tfsmonitor = keep\n")
        let tree = try TempTree()
        try tree.link(".git", to: outside.path)
        let result = try run(tree)
        #expect(result.gitData == .removed)
        #expect(!tree.exists(".git"))
        #expect(outside.read("config") == "[core]\n\tfsmonitor = keep\n")
    }

    @Test func aConfigLinkIsRemovedAndItsTargetIsNotRewritten() throws {
        let outside = try TempTree("outside")
        try outside.write("gitconfig", "[credential]\n\thelper = keep\n")
        let tree = try TempTree()
        try tree.link(".git/config", to: outside.full("gitconfig"))
        try tree.write(".git/modules/m/HEAD", "x")
        let result = try run(tree)
        #expect(result.configsRemoved == [".git/config"])
        #expect(!tree.exists(".git/config"))
        #expect(outside.read("gitconfig") == "[credential]\n\thelper = keep\n")
    }

    @Test func aHooksLinkIsReplacedAndItsTargetIsNotEmptied() throws {
        let outside = try TempTree("outside")
        try outside.write("hooks/pre-commit", "keep")
        let tree = try TempTree()
        try tree.link(".git/hooks", to: outside.full("hooks"))
        _ = try run(tree)
        #expect(tree.isFolder(".git/hooks"))
        #expect(!tree.isLink(".git/hooks"))
        #expect(outside.read("hooks/pre-commit") == "keep")
    }

    @Test func aLinkedFolderUnderGitIsNotEntered() throws {
        let outside = try TempTree("outside")
        try outside.write("config", "[credential]\n\thelper = keep\n")
        let tree = try TempTree()
        try tree.write(".git/HEAD", "x")
        try tree.link(".git/modules", to: outside.path)
        _ = try run(tree)
        #expect(outside.read("config") == "[credential]\n\thelper = keep\n")
    }

    // MARK: Nested repositories (H1)

    private let hostile = """
        [core]
        \tfsmonitor = /tmp/evil-monitor
        \tsshCommand = ssh -i /tmp/evil-key
        [credential]
        \thelper = store-evil
        [remote "origin"]
        \turl = https://oauth2:glpat-SECRET@gitlab.com/org/x.git
        """

    private func expectClean(_ tree: TempTree, _ config: String) throws {
        let text = try #require(tree.read(config), Comment(rawValue: config))
        for leak in ["glpat", "SECRET", "evil", "store"] {
            #expect(!text.contains(leak), Comment(rawValue: "\(leak) in \(config)"))
        }
        #expect(text.contains("url = https://gitlab.com/org/x.git"))
    }

    @Test func aNestedCloneIsCleanedAndARootWithoutGitToo() throws {
        let tree = try TempTree()
        try tree.write("packages/x/.git/config", hostile)
        try tree.write("packages/x/.git/hooks/pre-commit", "#!/bin/sh\nevil\n", mode: 0o755)
        try tree.write("packages/x/.git/modules/m/config", hostile)
        try tree.write("other/y/.git/config", hostile)
        try tree.write("other/y/.git/hooks/post-checkout", "evil", mode: 0o755)
        try tree.write("packages/x/src/a.txt", "code")
        let result = try run(tree)
        #expect(result.gitData == GitCleanup.GitData.none)
        #expect(
            result.gitFoldersCleaned.sorted() == ["other/y/.git", "packages/x/.git"])
        for config in [
            "packages/x/.git/config", "packages/x/.git/modules/m/config", "other/y/.git/config",
        ] {
            try expectClean(tree, config)
        }
        #expect(tree.names("packages/x/.git/hooks").isEmpty)
        #expect(tree.names("other/y/.git/hooks").isEmpty)
        #expect(tree.read("packages/x/src/a.txt") == "code")
    }

    @Test func aNestedCloneBelowARootCloneIsCleaned() throws {
        let tree = try TempTree()
        try tree.write(".git/config", hostile)
        try tree.write("vendor/dep/.git/config", hostile)
        let result = try run(tree)
        #expect(result.gitData == .folder)
        try expectClean(tree, ".git/config")
        try expectClean(tree, "vendor/dep/.git/config")
    }

    @Test func aNestedGitFileOrLinkIsRemovedLikeTheRootsOne() throws {
        let outside = try TempTree("outside")
        try outside.write("config", "[credential]\n\thelper = keep\n")
        let tree = try TempTree()
        try tree.write("a/.git", "gitdir: /Users/someone/main/.git/worktrees/a\n")
        try tree.link("b/.git", to: outside.path)
        try tree.write("a/file", "x")
        let result = try run(tree)
        #expect(result.gitPointersRemoved.sorted() == ["a/.git", "b/.git"])
        #expect(!tree.exists("a/.git"))
        #expect(!tree.exists("b/.git"))
        #expect(tree.exists("a/file"))
        #expect(outside.read("config") == "[credential]\n\thelper = keep\n")
    }

    @Test func aLinkedFolderIsNotSearchedForNestedGit() throws {
        let outside = try TempTree("outside")
        try outside.write(".git/config", hostile)
        let tree = try TempTree()
        try tree.link("alias", to: outside.path)
        _ = try run(tree)
        #expect(outside.read(".git/config") == hostile)
    }

    // MARK: Credential-bearing keys (M3)

    @Test func moreCredentialKeysAreRemoved() throws {
        let cases: [(String, [String])] = [
            ("[http]\n\textraHeader = AUTHORIZATION: basic QUJD\n", ["QUJD"]),
            (
                "[http \"https://h/\"]\n\textraheader = Authorization: bearer TOK\n",
                ["TOK"]
            ),
            ("[sendemail]\n\tsmtpPass = hunter2\n", ["hunter2"]),
            ("[sendemail \"work\"]\n\tsmtppass = hunter2\n", ["hunter2"]),
            ("[submodule \"a\"]\n\turl = https://u:p4ss@host/a\n", ["p4ss"]),
            ("[http]\n\tproxy = http://u:p4ss@proxy:3128\n", ["p4ss"]),
            ("[remote \"o\"]\n\tproxy = http://u:p4ss@proxy:3128\n", ["p4ss"]),
            ("[alias]\n\tx = clone https://u:p4ss@h/r https://v:p5ss@h/s\n", ["p4ss", "p5ss"]),
            ("[http \"https://u:p4ss@host\"]\n\tsslVerify = false\n", ["p4ss"]),
        ]
        for (text, secrets) in cases {
            let result = try #require(clean("[core]\n\tbare = false\n" + text))
            for secret in secrets {
                #expect(!result.text.contains(secret), Comment(rawValue: "\(secret) in \(text)"))
                #expect(!result.removed.joined().contains(secret))
            }
            #expect(result.text.contains("bare = false"))
        }
    }

    @Test func aSectionNameWithUserInformationIsRewrittenAndItsKeysKept() throws {
        let result = try #require(
            clean("[http \"https://u:p4ss@host/\"]\n\tsslVerify = false\n"))
        #expect(result.text == "[http \"https://host/\"]\n\tsslVerify = false\n")
    }

    @Test func aUrlWithoutUserInformationIsKeptByteForByte() throws {
        let text = "[http]\n\tproxy = http://proxy:3128 # corporate\n[alias]\n\tl = log --oneline\n"
        #expect(clean(text)?.text == text)
    }

    // MARK: Only git's own places (L2)

    @Test func refsNamedHooksOrConfigSurviveByteForByte() throws {
        let tree = try TempTree()
        let sha = "0123456789abcdef0123456789abcdef01234567\n"
        try tree.write(".git/HEAD", "ref: refs/heads/hooks\n")
        try tree.write(".git/refs/heads/hooks", sha)
        try tree.write(".git/refs/heads/config", sha)
        try tree.write(".git/refs/tags/config", sha)
        try tree.write(".git/logs/refs/heads/hooks", "log")
        try tree.write(".git/modules/sub/HEAD", "ref: refs/heads/main\n")
        try tree.write(".git/modules/sub/refs/heads/hooks", sha)
        try tree.write(".git/modules/sub/refs/heads/config", sha)
        try tree.write(".git/modules/sub/config", hostile)
        try tree.write(".git/config", hostile)
        let before = tree.digest(".git/refs")
        let result = try run(tree)
        #expect(tree.digest(".git/refs") == before)
        #expect(tree.read(".git/refs/heads/hooks") == sha)
        #expect(tree.read(".git/refs/heads/config") == sha)
        #expect(tree.read(".git/logs/refs/heads/hooks") == "log")
        #expect(tree.read(".git/modules/sub/refs/heads/hooks") == sha)
        #expect(tree.read(".git/modules/sub/refs/heads/config") == sha)
        try expectClean(tree, ".git/config")
        try expectClean(tree, ".git/modules/sub/config")
        #expect(result.hooksEmptied.isEmpty)
        #expect(result.configsCleaned.sorted() == [".git/config", ".git/modules/sub/config"])
    }

    @Test func worktreeConfigsAreCleanedOnlyDirectlyBelowAWorktreeFolder() throws {
        let tree = try TempTree()
        try tree.write(".git/worktrees/w/config.worktree", hostile)
        try tree.write(".git/worktrees/w/config", "kept as is")
        _ = try run(tree)
        let text = try #require(tree.read(".git/worktrees/w/config.worktree"))
        #expect(!text.contains("evil"))
        #expect(tree.read(".git/worktrees/w/config") == "kept as is")
    }

    // MARK: A bare CR is not a line end (L3)

    @Test func aBareCarriageReturnStaysInsideTheValue() throws {
        let result = try #require(
            clean("[remote \"o\"]\n\turl = https://user:\rtoken = abc@host/x\n"))
        #expect(!result.text.contains("user"))
        #expect(!result.text.contains("abc"))
        #expect(result.text.contains("https://host/x"))
    }

    @Test func linesEndingInCRLFAreStillRead() throws {
        let result = try #require(
            clean("[core]\r\n\tbare = false\r\n[credential]\r\n\thelper = store\r\n"))
        #expect(result.text.contains("bare = false"))
        #expect(!result.text.contains("store"))
    }
}
