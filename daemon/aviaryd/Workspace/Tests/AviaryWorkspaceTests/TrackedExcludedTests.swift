import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

@Suite struct TrackedExcludedTests {
    private func writeIndex(_ tree: TempTree, _ bytes: [UInt8], at relative: String = ".git/index")
        throws
    {
        try tree.folder((tree.full(relative) as NSString).deletingLastPathComponent)
        try Data(bytes).write(to: URL(fileURLWithPath: tree.full(relative)))
    }

    private func list(_ tree: TempTree, extra: [String] = []) -> TrackedExcludedResult {
        let fd = tree.descriptor()
        defer { close(fd) }
        return TrackedExcluded.list(root: fd, exclusions: Exclusions(extraPatterns: extra))
    }

    private func index(_ paths: [String], version: UInt32 = 2) -> [UInt8] {
        IndexBytes.index(version: version, paths.map { IndexBytes.Entry($0) })
    }

    @Test func listsTrackedPathsThatMatchByNameOnly() throws {
        let tree = try TempTree()
        // The files need not exist: the index alone decides, as in a workspace where they
        // were already removed.
        try writeIndex(
            tree,
            index([
                ".env", ".env.example", "app/certs/site.pem", "src/main.swift", "web/.npmrc",
                "secrets/notes.txt", "secrets/deep/a.txt", ".env",
            ]))
        let result = list(tree, extra: ["secrets"])
        #expect(result.notListedReason == nil)
        #expect(
            result.files.map(\.path) == [
                ".env", "app/certs/site.pem", "secrets/deep/a.txt", "secrets/notes.txt",
                "web/.npmrc",
            ])
        #expect(
            result.files.first { $0.path == "web/.npmrc" }?.reason
                == Exclusions.authFileByNameReason)
        #expect(
            result.files.first { $0.path == "secrets/notes.txt" }?.reason.contains("secrets")
                == true)
        let warning = try #require(result.warning)
        #expect(warning.hasPrefix("5 files tracked now match excluded patterns."))
        #expect(warning.contains("git history"))
        #expect(warning.contains("by name only"))
    }

    @Test func readsVersion4AndVersion3Indexes() throws {
        for version: UInt32 in [3, 4] {
            let tree = try TempTree()
            try writeIndex(tree, index(["a/id_rsa", "a/id_rsa.pub", "b.txt"], version: version))
            #expect(list(tree).files.map(\.path) == ["a/id_rsa", "a/id_rsa.pub"])
        }
    }

    @Test func nothingToSayWhenNoTrackedFileMatches() throws {
        let tree = try TempTree()
        try writeIndex(tree, index(["README.md", ".env.sample"]))
        let result = list(tree)
        #expect(result.files.isEmpty && result.warning == nil && result.notListedReason == nil)
    }

    @Test func warningNamesAtMostTenPaths() {
        let files = (0..<12).map { TrackedExcludedFile(path: "k\($0).pem", reason: "a key") }
        let warning = TrackedExcluded.warning(for: files) ?? ""
        #expect(warning.contains("k9.pem"))
        #expect(!warning.contains("k10.pem") && !warning.contains("k11.pem"))
        #expect(warning.contains("and 2 more"))
        #expect(!warning.contains("by name only"))
        let one = TrackedExcluded.warning(for: [files[0]]) ?? ""
        #expect(one.hasPrefix("1 file tracked now matches an excluded pattern."))
    }

    @Test func pathsInTheWarningCannotCarryTerminalControls() throws {
        let tree = try TempTree()
        try writeIndex(tree, index(["\u{1B}]0;title\u{07}x/.env", "a\nb.pem", "\u{202E}x.key"]))
        let warning = try #require(list(tree).warning)
        #expect(!warning.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
        #expect(!warning.unicodeScalars.contains { $0.value == 0x202E })
        #expect(
            warning.contains("\\u{1b}") && warning.contains("\\u{a}")
                && warning.contains("\\u{202e}"))
    }

    // Review A finding 1.1, ruling T10: a submodule's own index is not read, so the warning
    // says so, whether or not a file of the top level matched.
    @Test func submoduleAddsASentenceToTheWarning() throws {
        let tree = try TempTree()
        try writeIndex(
            tree,
            IndexBytes.index(
                version: 2,
                [IndexBytes.Entry("README.md"), IndexBytes.Entry("vendor/lib", mode: 0o160000)]))
        let quiet = list(tree)
        #expect(quiet.files.isEmpty && quiet.hasSubmodules && quiet.notListedReason == nil)
        #expect(quiet.warning?.contains(TrackedExcluded.submodulesSentence) == true)
        #expect(quiet.warning?.contains("tracked now") == true)

        let both = try TempTree()
        try writeIndex(
            both,
            IndexBytes.index(
                version: 4,
                [IndexBytes.Entry(".env"), IndexBytes.Entry("vendor/lib", mode: 0o160000)]))
        let warning = try #require(list(both).warning)
        #expect(warning.hasPrefix("1 file tracked now matches"))
        #expect(warning.hasSuffix(" " + TrackedExcluded.submodulesSentence))

        // No submodule: no sentence.
        let plain = try TempTree()
        try writeIndex(plain, index([".env"]))
        #expect(list(plain).warning?.contains("Submodules") == false)
    }

    // Review A finding 1.2, ruling T10: a path deeper than a workspace can hold is not listed.
    @Test func pathDeeperThanAWorkspaceIsNotListed() throws {
        let atLimit = Array(repeating: "d", count: TrackedExcluded.maxPathParts - 1) + [".env"]
        let tree = try TempTree()
        try writeIndex(tree, index([atLimit.joined(separator: "/")]))
        #expect(list(tree).files.map(\.path) == [atLimit.joined(separator: "/")])

        let deeper = ["d"] + atLimit
        let deep = try TempTree()
        try writeIndex(deep, index(["a.pem", deeper.joined(separator: "/"), "b.pem"]))
        let result = list(deep)
        #expect(result.files.isEmpty)
        #expect(result.notListedReason?.contains("parts") == true)
        #expect(result.warning?.hasPrefix("Aviary did not list") == true)

        // Parts are counted as `split` counts them.
        #expect(TrackedExcluded.partCount("a//b/") == 2)
        #expect(TrackedExcluded.partCount("") == 0)
    }

    // Review A finding 1.3: matches are kept while the index is read, so a fault after a match
    // must drop it.
    @Test func faultAfterAMatchDropsTheMatch() throws {
        let tree = try TempTree()
        try writeIndex(
            tree,
            IndexBytes.index(
                version: 3, [IndexBytes.Entry(".env"), IndexBytes.Entry("app/", mode: 0o040000)]))
        let result = list(tree)
        #expect(result.files.isEmpty)
        #expect(result.notListedReason?.contains("sparse index") == true)

        // Conflict stages of one path are listed once; a skip-hash index is read.
        var stages = [IndexBytes.Entry(".env"), IndexBytes.Entry(".env"), IndexBytes.Entry(".env")]
        for i in 0..<3 { stages[i].stage = UInt16(i + 1) }
        let conflict = try TempTree()
        try writeIndex(
            conflict,
            IndexBytes.body(version: 2, entries: stages) + [UInt8](repeating: 0, count: 20))
        #expect(list(conflict).files.map(\.path) == [".env"])
    }

    // Review A finding 1.4: a listed file carries a printable form; its raw path is kept as is.
    @Test func listedFileCarriesAPrintableForm() throws {
        let raw = "\u{1B}[2J\u{9B}x/.env"
        let tree = try TempTree()
        try writeIndex(tree, index([raw]))
        let file = try #require(list(tree).files.first)
        #expect(file.path == raw)
        #expect(file.displayPath == "\\u{1b}[2J\\u{9b}x/.env")
        #expect(
            !file.displayPath.unicodeScalars.contains { $0.properties.generalCategory == .control })
    }

    // Review A finding 1.5: a printed name is cut at 200 characters, never inside an escape.
    @Test func printedNameIsCut() throws {
        let long = String(repeating: "a", count: 4000) + ".pem"
        let file = TrackedExcludedFile(path: long, reason: "a key")
        #expect(file.displayPath == String(repeating: "a", count: 200) + "...")
        let exact = String(repeating: "b", count: TrackedExcluded.maxPrintedCharacters)
        #expect(TrackedExcluded.printable(exact) == exact)
        // 198 letters and an escape of 6: the escape does not fit and is left out whole.
        let edge = String(repeating: "c", count: 198) + "\u{1B}"
        #expect(TrackedExcluded.printable(edge) == String(repeating: "c", count: 198) + "...")

        let controls = String(repeating: "\u{1B}", count: 4000) + ".pem"
        let files = (0..<12).map { TrackedExcludedFile(path: controls + "\($0)", reason: "a key") }
        let warning = try #require(TrackedExcluded.warning(for: files))
        let bound = 400 + TrackedExcluded.maxNamedPaths * (TrackedExcluded.maxPrintedCharacters + 5)
        #expect(warning.unicodeScalars.count < bound)
    }

    @Test func noRepositoryAndGitAsAFileAreQuiet() throws {
        let none = try TempTree()
        #expect(list(none).warning == nil)
        #expect(list(none).notListedReason != nil)

        let worktree = try TempTree()
        try worktree.write(".git", "gitdir: /elsewhere/.git/worktrees/x\n")
        let result = list(worktree)
        #expect(result.files.isEmpty && result.warning == nil)
        #expect(result.notListedReason?.contains("file") == true)

        let noIndex = try TempTree()
        try noIndex.folder(".git")
        #expect(list(noIndex).warning == nil && list(noIndex).files.isEmpty)
    }

    @Test func indexThatIsASymbolicLinkIsNotFollowed() throws {
        let outside = try TempTree("outside")
        try writeIndex(outside, index([".env"]), at: "index")
        let tree = try TempTree()
        try tree.folder(".git")
        try tree.link(".git/index", to: outside.full("index"))
        let result = list(tree)
        #expect(result.files.isEmpty)
        #expect(result.notListedReason?.contains("symbolic link") == true)
        #expect(result.warning != nil)
    }

    @Test func gitFolderThatIsASymbolicLinkIsNotFollowed() throws {
        let outside = try TempTree("outside")
        try writeIndex(outside, index([".env"]), at: "repo/index")
        let tree = try TempTree()
        try tree.link(".git", to: outside.full("repo"))
        let result = list(tree)
        #expect(result.files.isEmpty)
        #expect(result.notListedReason?.contains("symbolic link") == true)
    }

    @Test func indexThatIsNotARegularFileIsRefused() throws {
        let tree = try TempTree()
        try tree.folder(".git")
        #expect(mkfifo(tree.full(".git/index"), 0o600) == 0)
        let result = list(tree)
        #expect(result.files.isEmpty)
        #expect(result.notListedReason?.contains("regular file") == true)

        let folder = try TempTree()
        try folder.folder(".git/index")
        #expect(list(folder).files.isEmpty && list(folder).warning != nil)
    }

    @Test func damagedOrSplitIndexIsNotListedWithItsReason() throws {
        let tree = try TempTree()
        try writeIndex(
            tree,
            IndexBytes.index(
                version: 2, [IndexBytes.Entry(".env")],
                extensions: [("link", [UInt8](repeating: 0, count: 20))]))
        let split = list(tree)
        #expect(split.files.isEmpty)
        #expect(split.warning?.contains("split index") == true)

        let damaged = try TempTree()
        try writeIndex(damaged, Array("DIRC".utf8) + [0, 0, 0, 2, 0, 0, 0, 9])
        #expect(list(damaged).files.isEmpty && list(damaged).warning != nil)
    }

    @Test func pathMatchingFollowsTheWalk() throws {
        let rules = Exclusions(extraPatterns: ["build", "/config/*.json", "*.secret"])
        #expect(rules.reason(forPath: "a/b/server.key") == "a key or certificate file")
        #expect(rules.reason(forPath: "a/.env.example") == nil)
        #expect(rules.reason(forPath: "x/build/out.txt") == "matches the exclude pattern build")
        #expect(rules.reason(forPath: "config/app.json") != nil)
        #expect(rules.reason(forPath: "sub/config/app.json") == nil)
        #expect(rules.reason(forPath: "a/.yarnrc.yml") == Exclusions.authFileByNameReason)
        #expect(rules.reason(forPath: "a/.yarnrc.yml.bak") == nil)
        // A submodule is a folder: built-in names apply to files only.
        #expect(rules.reason(forPath: "vendor/x.pem", isFolder: true) == nil)
        #expect(rules.reason(forPath: "vendor/x.secret", isFolder: true) != nil)
        // A folder named .git is never entered.
        #expect(rules.reason(forPath: "sub/.git/x.pem") == nil)
        #expect(rules.reason(forPath: "") == nil)

        // The same answer as the walk over real files, for names that need no content.
        let tree = try TempTree()
        let files = [
            ".env", "a/b/server.key", "x/build/out.txt", "config/app.json", "sub/config/app.json",
            "keep.txt", "deep/id_ed25519.pub", "d/e.secret", "d/f.txt",
        ]
        for file in files { try tree.write(file, "x") }
        let fd = tree.descriptor()
        defer { close(fd) }
        let removed = try rules.apply(to: fd)
        let byPath = files.filter { rules.reason(forPath: $0) != nil }.sorted()
        // The walk reports a removed folder once, by its own path.
        let walked = removed.map(\.path)
        for path in byPath {
            #expect(walked.contains { path == $0 || path.hasPrefix($0 + "/") }, "\(path)")
        }
        for path in walked { #expect(byPath.contains { $0 == path || $0.hasPrefix(path + "/") }) }
    }
}
