import AviaryKit
import Foundation
import Testing

@testable import aviary

/// `aviary completion` and the live values of the completion call. Every
/// test uses a temporary home and an `AVIARY_ROOT` inside it, and the fake daemon.
@Suite(.serialized) struct CompletionCommandTests {
    /// The parser's completion call for `argument` of the command `words` names, after the
    /// `typed` words, with an empty prefix.
    static func call(
        _ words: [String], typed: [String] = [], argument: String = "positional@0"
    ) -> [String] {
        let line = ["aviary"] + words + typed
        return ["---completion"] + words + ["--", argument, "\(line.count)", "0"] + line + [""]
    }

    /// A source with fixed values.
    static func source(runs: [String]) -> CompletionSource {
        CompletionSource(runIds: { runs }, buildIds: { [] })
    }

    @Test(arguments: ShimShell.allCases)
    func eachShellsScriptNamesTheSubcommands(shell: ShimShell) async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(["completion", shell.rawValue])
        #expect(result.status == ExitStatus.valid)
        #expect(!result.output.isEmpty)
        for word in ["ps", "stop", "attach", "settings", "completion", "image"] {
            #expect(result.output.contains(word))
        }
        #expect(result.output.contains("---completion stop"))
    }

    @Test func installWritesOnlyUnderTheInjectedRoot() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let root = sandbox.home + "/.aviary-preview"
        let before = try listing(sandbox.home)
        let result = await sandbox.run(
            ["completion", "install", "--shell", "zsh"], environment: ["AVIARY_ROOT": root])
        #expect(result.status == ExitStatus.valid)
        let file =
            URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            + "/completion/aviary.zsh"
        let written = try String(contentsOfFile: file, encoding: .utf8)
        #expect(written.contains("#compdef aviary"))
        #expect(result.output.contains("source '" + file + "'"))
        #expect(result.output.contains(".zshrc"))
        // Only the root's new folder and file are new; no startup file was touched.
        let after = try listing(sandbox.home)
        let added = after.subtracting(before)
        #expect(
            added == [
                ".aviary-preview", ".aviary-preview/completion",
                ".aviary-preview/completion/aviary.zsh",
            ])
        #expect(!FileManager.default.fileExists(atPath: sandbox.home + "/.zshrc"))
    }

    @Test func installRefusesALinkThatPointsOutside() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let root = sandbox.home + "/.aviary-preview"
        let outside = sandbox.folder + "/outside"
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/completion", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try "keep".write(toFile: outside + "/target", atomically: false, encoding: .utf8)
        // A link at the file.
        try fm.createSymbolicLink(
            atPath: root + "/completion/aviary.bash", withDestinationPath: outside + "/target")
        let file = await sandbox.run(
            ["completion", "install", "--shell", "bash"], environment: ["AVIARY_ROOT": root])
        #expect(file.status == ExitStatus.failure)
        #expect(file.error.contains("is a link"))
        #expect(try String(contentsOfFile: outside + "/target", encoding: .utf8) == "keep")
        // A link at the folder.
        try fm.removeItem(atPath: root + "/completion")
        try fm.createSymbolicLink(atPath: root + "/completion", withDestinationPath: outside)
        let folder = await sandbox.run(
            ["completion", "install", "--shell", "fish"], environment: ["AVIARY_ROOT": root])
        #expect(folder.status == ExitStatus.failure)
        #expect(!fm.fileExists(atPath: outside + "/aviary.fish"))
        #expect(try fm.contentsOfDirectory(atPath: outside) == ["target"])
    }

    @Test func runIdsComeFromTheDaemon() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.runs = [summary("01RUNA"), summary("01RUNB")]
        }
        let status = await AviaryCLI.run(
            arguments: Self.call(["stop"]), context: world.context,
            completion: .daemon(world.launcher(), context: world.context, answerWait: 60))
        #expect(status == ExitStatus.valid)
        #expect(world.stdout.contains("01RUNA"))
        #expect(world.stdout.contains("01RUNB"))
        #expect(world.stderr.isEmpty)
    }

    @Test func settingKeysAndAgentIdsAreLocal() async throws {
        let world = try RunWorld()
        let keys = await AviaryCLI.run(
            arguments: Self.call(["settings", "set"], typed: ["01RUNA"], argument: "positional@1"),
            context: world.context, completion: Self.source(runs: []))
        #expect(keys == ExitStatus.valid)
        #expect(world.stdout.contains("vm.cpus"))
        let agents = await AviaryCLI.run(
            arguments: Self.call(["run"], argument: "--agent"), context: world.context,
            completion: Self.source(runs: []))
        #expect(agents == ExitStatus.valid)
        #expect(world.stdout.contains("claude-code"))
    }

    /// Completion of `--agent` leaves out a disabled agent.
    @Test func aDisabledAgentIsNotCompleted() async throws {
        let world = try RunWorld()
        world.agentsFolder = ShimInstallerTests.bundledAgentsFolder
        let root = world.home + "/.aviary"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try """
        {"schema": 1, "kind": "Policy", "id": "acme", "version": 1,
         "force": {"agents": {"codex": {"enabled": false}}}}
        """.write(toFile: root + "/policy.yaml", atomically: true, encoding: .utf8)
        _ = await AviaryCLI.run(
            arguments: Self.call(["run"], argument: "--agent"), context: world.context,
            completion: Self.source(runs: []))
        #expect(world.stdout.contains("claude-code") && !world.stdout.contains("codex"))
    }

    @Test func hostileValuesAreDropped() async throws {
        let hostile = [
            "\u{1B}[31mred", "two\nlines", "$(rm -rf x)", "`id`", "-rf", "a b", "ok;no", "",
            "good-1", "run.vm:2/x@y+z_.",
        ]
        #expect(CompletionValues.filter(hostile) == ["good-1", "run.vm:2/x@y+z_."])
        let many = (0..<500).map { "run\($0)" }
        #expect(CompletionValues.filter(many).count == CompletionValues.limit)

        let world = try RunWorld()
        let status = await AviaryCLI.run(
            arguments: Self.call(["attach"]), context: world.context,
            completion: Self.source(runs: hostile))
        #expect(status == ExitStatus.valid)
        #expect(world.stdout.contains("good-1"))
        for bad in ["\u{1B}", "$(", "`", "-rf", "a b", "two"] {
            #expect(!world.stdout.contains(bad))
        }
    }

    @Test func noDaemonGivesNothingAndStartsNothing() async throws {
        let world = try RunWorld()
        let launcher = world.launcher(reachable: false, mode: .openApp)
        let status = await AviaryCLI.run(
            arguments: Self.call(["stop"]), context: world.context,
            completion: .daemon(launcher, context: world.context))
        #expect(status == ExitStatus.valid)
        #expect(world.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(world.stderr.isEmpty)
        #expect(world.opened.withLock { $0 } == 0)
        #expect(world.connections.withLock { $0 } == 1)
    }

    @Test func aBrokenCompletionCallPrintsNothing() async throws {
        let world = try RunWorld()
        let status = await AviaryCLI.run(
            arguments: ["---completion", "no-such-command", "--", "x"], context: world.context,
            completion: Self.source(runs: ["01RUNA"]))
        #expect(status == ExitStatus.valid)
        #expect(world.stdout.isEmpty)
        #expect(world.stderr.isEmpty)
    }

    // MARK: Helpers

    private func summary(_ id: String) -> RunSummary {
        RunSummary(
            id: id, projectId: "p", agentId: "claude-code", state: .running, cwd: "/x",
            profile: "default")
    }

    /// Every path below `folder`, relative to it.
    private func listing(_ folder: String) throws -> Set<String> {
        let items = FileManager.default.enumerator(atPath: folder)?.allObjects as? [String] ?? []
        return Set(items)
    }
}
