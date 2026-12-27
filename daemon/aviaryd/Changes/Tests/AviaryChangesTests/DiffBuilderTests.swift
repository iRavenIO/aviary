import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// The repository root, from this file's place in it.
private let repositoryRoot: String = {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<6 { url.deleteLastPathComponent() }
    return url.path
}()

private let builtHelper = repositoryRoot + "/.build/go/av-diff"
private let diffProfile = repositoryRoot + "/sandbox/diff.sb"

/// The change set builder: kinds, flags, reasons, excluded names, protected paths and the
/// real av-diff under the real profile.
@Suite struct DiffBuilderTests {
    private func record(_ lines: [String]) throws -> DiffTreeOutput {
        var checker = TreeRecordChecker(start: Wire.start())
        for line in lines { try checker.take(Array(line.utf8)) }
        return try checker.finish(status: 0)
    }

    private func build(
        _ lines: [String],
        builder: ChangeSetBuilder = .init(exclusions: .init(), protected: .init())
    ) throws -> [String: Change] {
        let rows = builder.changes(from: try record(lines), changesetId: "cs")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.path, $0) })
    }

    @Test func protectedDefaultsAndExtras() {
        let p = ProtectedPaths(extra: ["secrets/*.yaml", "/top.txt"])
        for path in [
            "CLAUDE.md", "sub/AGENTS.md", ".claude/settings.json", "pkg/.claude/x/y",
            ".github/workflows/ci.yml", "build/rules.mk", "build.gradle.kts", "Dockerfile.dev",
            "app.xcodeproj/project.pbxproj", "secrets/a.yaml", "top.txt", "PACKAGE.JSON",
            "docker-compose.prod.yml", "go.sum",
        ] {
            #expect(p.matches(path), "\(path) should be protected")
        }
        for path in ["src/main.go", "claude.txt", ".github/README.md", "x/top.txt", "secrets"] {
            #expect(!p.matches(path), "\(path) should not be protected")
        }
        let noDefaults = ProtectedPaths(extra: ["x"], includeDefaults: false)
        #expect(!noDefaults.matches("package.json"))
        #expect(noDefaults.matches("a/x"))
    }

    @Test func flagsAndProtection() throws {
        let rows = try build([
            Wire.added("Makefile"),
            Wire.added("run.sh", ["headMode": 0o755, "flags": ["executableAdded"]]),
            Wire.added("plain.txt"),
            Wire.added("bidi\u{202E}txt.md"),
            Wire.summary(added: 4),
        ])
        #expect(rows["Makefile"]?.flags == [.protected])
        #expect(rows["run.sh"]?.flags == [.protected, .executableAdded])
        #expect(rows["plain.txt"]?.flags == [])
        #expect(rows["bidi\u{202E}txt.md"]?.flags == [.protected, .hiddenChars])
        #expect(rows["plain.txt"]?.agentHash == Wire.hashA)
        #expect(rows["plain.txt"]?.mode == 420)
        #expect(rows["plain.txt"]?.decision == .pending)
    }

    /// The permissions before a change are kept only when they are others.
    @Test func theOldPermissionsAreKeptWhenTheyChanged() throws {
        func modified(_ path: String, _ base: Int) -> String {
            Wire.added(
                path,
                [
                    "kind": "modified", "baseType": "file", "baseHash": Wire.hashB,
                    "baseMode": base, "baseSize": 3,
                ])
        }
        let rows = try build([
            modified("a", 0o755), modified("b", 0o644),
            Wire.summary(
                added: 0, ["modified": 2, "changes": 2, "headEntries": 2, "baseEntries": 2]),
        ])
        #expect(rows["a"]?.mode == 0o644 && rows["a"]?.baseMode == 0o755)
        #expect(rows["b"]?.mode == 0o644 && rows["b"]?.baseMode == nil)
    }

    @Test func daemonChecksExcludedNamesItself() throws {
        // The helper missed `.ENV.local` and a pattern of the project; the daemon catches both
        // and lists them by name only.
        let builder = ChangeSetBuilder(
            exclusions: Exclusions(extraPatterns: ["private/**", "*.secret"]),
            protected: .init())
        let rows = try build(
            [
                Wire.added(".ENV.local"), Wire.added("a/token.secret"), Wire.added("ok.txt"),
                Wire.added(".npmrc"), Wire.summary(added: 4),
            ], builder: builder)
        for path in [".ENV.local", "a/token.secret"] {
            let row = try #require(rows[path])
            #expect(row.flags.contains(.notAppliable))
            #expect(row.reason != nil)
            #expect(row.agentHash == nil && row.baseHash == nil && row.mode == nil)
        }
        #expect(rows["ok.txt"]?.flags.contains(.notAppliable) == false)
        // `.npmrc` without a token is the helper's call.
        #expect(rows[".npmrc"]?.flags.contains(.notAppliable) == false)
    }

    @Test func startMessageCarriesTheDaemonPatterns() throws {
        let builder = ChangeSetBuilder(
            exclusions: Exclusions(extraPatterns: ["*.secret"]), protected: .init(),
            aviaryFiles: [".aviary"])
        let start = builder.startMessage()
        let json = String(decoding: try JSONEncoder().encode(start), as: UTF8.self)
        #expect(json.contains(#""pattern":"*.secret""#))
        #expect(json.contains(#""pattern":".env.example""#) && json.contains(#""keep":true"#))
        #expect(json.contains(#""vmLocal":["node_modules""#))
        #expect(json.contains(#""v":1"#))
        for name in [".env", "x.pem", "id_ed25519", ".netrc", ".git-credentials", "a.keystore"] {
            #expect(
                start.exclude.contains { !$0.keep && fnmatch($0.pattern, name, FNM_CASEFOLD) == 0 },
                "\(name)")
        }
    }

    // MARK: The real helper under the real profile

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: builtHelper)))
    func realRunStoresTheChangeSet() async throws {
        let f = try DiffFixture()
        try f.write("src/a.txt", in: f.base, "one\ntwo\n")
        try f.write("src/a.txt", in: f.head, "one\n2\n")
        try f.write("src/b.txt", in: f.head, "new file\n")
        try f.write("gone.txt", in: f.base, "bye\n")
        try f.write("docs/old.md", in: f.base, "moved content\n")
        try f.write("docs/new.md", in: f.head, "moved content\n")
        try f.write("run.sh", in: f.base, "#!/bin/sh\n")
        try f.write("run.sh", in: f.head, "#!/bin/sh\n", mode: 0o755)
        try f.write("package.json", in: f.base, "{}\n")
        try f.write("package.json", in: f.head, "{\"scripts\":{}}\n")
        try f.write(".env", in: f.head, "TOKEN=secret\n")
        try f.write(".git/config", in: f.head, "[core]\n")
        try f.write("node_modules/x/index.js", in: f.head, "x\n")
        #expect(symlink("/etc/hosts", f.head + "/link") == 0)

        let (database, runId) = try await f.database()
        let helper = try DiffHelper(executable: builtHelper, profile: diffProfile)
        let builder = ChangeSetBuilder(exclusions: .init(), protected: .init())
        let set = try await builder.make(
            helper: helper, base: f.base, head: f.head, database: database, changeSetId: "cs1",
            runId: runId, checkpointN: 1, incomplete: false, createdAt: 10)
        let (rows, status) = try await database.read { db in
            (try db.changes(changesetId: "cs1", limit: 100), try db.run(id: runId)?.changeStatus)
        }
        try await database.close()
        let byPath = Dictionary(uniqueKeysWithValues: rows.map { ($0.path, $0) })
        #expect(
            Set(byPath.keys)
                == [
                    "src/a.txt", "src/b.txt", "gone.txt", "docs/new.md", "run.sh", "package.json",
                    ".env", "link",
                ])
        #expect(byPath["src/a.txt"]?.kind == .modified)
        #expect(byPath["src/a.txt"]?.agentHash?.count == 64)
        #expect(byPath["src/b.txt"]?.kind == .added)
        #expect(byPath["gone.txt"]?.kind == .deleted)
        #expect(byPath["docs/new.md"]?.kind == .renamed)
        #expect(byPath["docs/new.md"]?.oldPath == "docs/old.md")
        #expect(byPath["run.sh"]?.kind == .modeChanged)
        #expect(byPath["run.sh"]?.flags.isSuperset(of: [.executableAdded, .protected]) == true)
        #expect(byPath["run.sh"]?.mode == 0o755)
        #expect(byPath["package.json"]?.flags.contains(.protected) == true)
        let env = try #require(byPath[".env"])
        #expect(env.flags.contains(.notAppliable) && env.agentHash == nil)
        let link = try #require(byPath["link"])
        #expect(link.flags.isSuperset(of: [.symlink, .notAppliable, .protected]))
        #expect(link.reason == HelperReason.symlink)
        #expect(set.stats?.total == 8)
        #expect(set.stats?.renamed == 1 && set.stats?.deleted == 1)
        #expect(set.state == .pending && status == .pending)

        // The file diff on request: bounded, not stored.
        let diff = try await helper.file(base: f.base, head: f.head, path: "src/a.txt")
        #expect(diff.binary == false)
        #expect(diff.hunks.flatMap(\.lines).contains(FileDiff.Line(op: .added, text: "2\n")))
        let linkDiff = try await helper.file(base: f.base, head: f.head, path: "link")
        #expect(linkDiff.reason == "symlink" && linkDiff.hunks.isEmpty)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: builtHelper)))
    func realHelperCannotReadAFolderOutsideTheProfile() async throws {
        let f = try DiffFixture()
        let outside = f.root + "/outside"
        try f.write("secret.txt", in: outside, "secret\n")
        // The profile is given base and head; the helper is pointed at another folder.
        var helper = try DiffHelper(executable: builtHelper, profile: diffProfile)
        helper.timeLimitOverride = .seconds(20)
        let process = DiffProcess(
            path: DiffHelper.sandboxExec,
            argv: [
                DiffHelper.sandboxExec, "-D", "BASE_DIR=\(f.base)", "-D", "HEAD_DIR=\(f.head)",
                "-D", "HELPER=\(builtHelper)", "-f", diffProfile, builtHelper, "tree", "--base",
                f.base, "--head", outside,
            ],
            input: Array(try JSONEncoder().encode(Wire.start())),
            maxLine: DiffLimits.maxRecordBytes, maxTotal: 1 << 20, timeLimit: .seconds(20))
        var lines: [String] = []
        let ended = try process.run { (line: inout [UInt8]) throws(DiffFailure) in
            lines.append(String(decoding: line, as: UTF8.self))
        }
        #expect(ended.status != 0)
        #expect(!lines.joined().contains("secret"))
        #expect(ended.stderr.contains("not permitted"))
    }
}
