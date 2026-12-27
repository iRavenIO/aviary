import Foundation
import Testing

@testable import aviary

/// Every test uses a temporary home folder; none touches the real one.
@Suite struct ShimInstallerTests {
    let command = "/Applications/Aviary.app/Contents/Helpers/aviary"

    func makeHome() throws -> String {
        let path =
            FileManager.default.temporaryDirectory.path
            + "/aviary-shims-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func text(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    func put(_ content: String, _ path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    @Test func writesTheTwoShims() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try ShimInstaller(home: home, command: command).install(shell: .zsh)
        #expect(
            text(home + "/.aviary/bin/claude")
                == "#!/bin/sh\nexec \"\(command)\" run -i --agent claude-code -- \"$@\"\n")
        #expect(text(home + "/.aviary/bin/aviary") == "#!/bin/sh\nexec \"\(command)\" \"$@\"\n")
        #expect(FileManager.default.isExecutableFile(atPath: home + "/.aviary/bin/claude"))
        #expect(FileManager.default.isExecutableFile(atPath: home + "/.aviary/bin/aviary"))
    }

    @Test func installIsIdempotentAndKeepsOutsideBytes() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let original = "# mine\nalias ll='ls -l'\n\u{FF}caf\u{E9}\n"
        try put(original, home + "/.zshrc")
        let installer = ShimInstaller(home: home, command: command)
        try installer.install(shell: .zsh)
        let once = try #require(text(home + "/.zshrc"))
        #expect(once.hasPrefix(original))
        try installer.install(shell: .zsh)
        #expect(text(home + "/.zshrc") == once)
        #expect(once.components(separatedBy: ShimInstaller.openMarker).count == 2)
    }

    @Test func existingBlockIsReplacedInPlace() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let before = "head\n"
        let after = "tail after\n"
        try put(
            before + "\n# >>> aviary >>>\nold line\n# <<< aviary <<<\n" + after, home + "/.zshrc")
        try ShimInstaller(home: home, command: command).install(shell: .zsh)
        let result = try #require(text(home + "/.zshrc"))
        #expect(!result.contains("old line"))
        #expect(result.hasPrefix(before + "\n# >>> aviary >>>\nexport PATH="))
        #expect(result.hasSuffix("# <<< aviary <<<\n" + after))
        #expect(result.components(separatedBy: ShimInstaller.openMarker).count == 2)
    }

    @Test func removeRestoresTheOriginalBytes() throws {
        for shell in ShimShell.allCases {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(atPath: home) }
            let file = home + "/" + shell.startupFile
            let original = "line one\nline two\n"
            try put(original, file)
            let installer = ShimInstaller(home: home, command: command)
            try installer.install(shell: shell)
            #expect(text(file) != original)
            try installer.remove()
            #expect(text(file) == original)
            #expect(!FileManager.default.fileExists(atPath: home + "/.aviary"))
        }
    }

    @Test func removeLeavesAFileThatIsNotOurs() throws {
        let home = try makeHome()
        let installer = ShimInstaller(home: home, command: "/tmp/aviary")
        try installer.install(shell: .zsh)
        let own = home + "/.aviary/bin/mine"
        try Data("kept".utf8).write(to: URL(fileURLWithPath: own))
        try installer.remove()
        #expect(text(own) == "kept")
        let left = try FileManager.default.contentsOfDirectory(atPath: home + "/.aviary/bin")
        #expect(left == ["mine"])
    }

    @Test func aLinkedStartupFileStaysALinkAndKeepsItsMode() throws {
        let fm = FileManager.default
        for original in ["export A=1\n", ""] {
            let home = try makeHome()
            let target = home + "/settings-zshrc"
            let link = home + "/.zshrc"
            _ = fm.createFile(
                atPath: target, contents: Data(original.utf8),
                attributes: [.posixPermissions: 0o600])
            try fm.createSymbolicLink(atPath: link, withDestinationPath: target)
            let installer = ShimInstaller(home: home, command: "/tmp/aviary")
            try installer.install(shell: .zsh)
            #expect(text(target)?.contains(">>> aviary >>>") == true)
            try installer.remove()
            let destination = try fm.destinationOfSymbolicLink(atPath: link)
            let mode = try fm.attributesOfItem(atPath: target)[.posixPermissions] as? Int
            #expect(destination == target)
            #expect(text(target) == original)
            #expect(mode == 0o600)
        }
    }

    @Test func eachShellGetsItsOwnFile() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = ShimInstaller(home: home, command: command)
        try installer.install(shell: .fish)
        let fish = try #require(text(home + "/.config/fish/config.fish"))
        #expect(fish.contains("set -gx PATH"))
        #expect(!FileManager.default.fileExists(atPath: home + "/.zshrc"))
        try installer.install(shell: .bash)
        let bash = try #require(text(home + "/.bash_profile"))
        // Absent `.bash_profile` is made to source `.bashrc`.
        #expect(bash.contains(".bashrc"))
        #expect(bash.contains("export PATH="))
        #expect(!FileManager.default.fileExists(atPath: home + "/.bashrc"))
        // An existing `.bash_profile` is not given the source line.
        let other = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: other) }
        try put("x\n", other + "/.bash_profile")
        try ShimInstaller(home: other, command: command).install(shell: .bash)
        #expect(!(text(other + "/.bash_profile") ?? "").contains(".bashrc"))
        // Removing the block of a file the installer created removes the file.
        try installer.remove()
        #expect(!FileManager.default.fileExists(atPath: home + "/.bash_profile"))
    }

    @Test func planShowsTheLinesAndWritesNothing() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let plan = try ShimInstaller(home: home, command: command).plan(shell: .zsh)
        #expect(
            plan.map(\.path) == [
                home + "/.aviary/bin/claude", home + "/.aviary/bin/aviary", home + "/.zshrc",
            ])
        let exec = "exec \"\(command)\" run -i --agent claude-code -- \"$@\""
        #expect(plan[0].lines == ["#!/bin/sh", exec])
        #expect(plan[2].lines.first == ShimInstaller.openMarker)
        #expect(plan[2].lines.last == ShimInstaller.closeMarker)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home).isEmpty)
    }

    /// The agent definitions the app bundles, read from the source tree.
    static let bundledAgentsFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("apps/Aviary/Resources/agents").path

    @Test func theShimListIsBuiltFromTheDefinitionsAndHoldsClaudeAndCodex() throws {
        let agents = ShimAgent.load(folder: Self.bundledAgentsFolder)
        #expect(
            agents == [
                ShimAgent(id: "claude-code", command: "claude"),
                ShimAgent(id: "codex", command: "codex"),
            ])
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = ShimInstaller(home: home, command: command, agents: agents)
        let plan = try installer.plan(shell: .zsh)
        #expect(
            plan.map(\.path) == [
                home + "/.aviary/bin/claude", home + "/.aviary/bin/codex",
                home + "/.aviary/bin/aviary", home + "/.zshrc",
            ])
        let exec = "exec \"\(command)\" run -i --agent codex -- \"$@\""
        #expect(plan[1].lines == ["#!/bin/sh", exec])
        try installer.install(shell: .zsh)
        #expect(FileManager.default.isExecutableFile(atPath: home + "/.aviary/bin/codex"))
        try installer.remove(shells: [.zsh])
        #expect(!FileManager.default.fileExists(atPath: home + "/.aviary/bin/codex"))
        // No folder gives the default agent's shim only.
        #expect(ShimAgent.load(folder: nil) == ShimAgent.fallback)
    }

    /// Security negative test: a definition whose command is not a plain file name, is the
    /// `aviary` shim, or repeats another agent's command never becomes a shim.
    @Test func aDefinitionCommandThatIsNoPlainNameIsNotAShim() throws {
        #expect(ShimAgent.isShimName("codex"))
        for bad in ["", "../x", "a/b", "aviary", "-x", ".x", "a b", "a\"b", "Codex", "x\n"] {
            #expect(!ShimAgent.isShimName(bad), "\(bad)")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-shim-agents-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let source = try String(
            contentsOfFile: Self.bundledAgentsFolder + "/codex.json", encoding: .utf8)
        func put(_ id: String, command: String) throws {
            let text =
                source
                .replacingOccurrences(of: #""id": "codex""#, with: "\"id\": \"\(id)\"")
                .replacingOccurrences(
                    of: #""command": "codex""#, with: "\"command\": \"\(command)\"")
            try text.write(toFile: root + "/\(id).json", atomically: true, encoding: .utf8)
        }
        try put("a-agent", command: "first")
        try put("b-agent", command: "first")
        try put("c-agent", command: "../bin")
        try put("d-agent", command: "aviary")
        #expect(ShimAgent.load(folder: root) == [ShimAgent(id: "a-agent", command: "first")])
    }

    @Test func refusesUnsafeCommandPathsAndBrokenBlocks() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        for bad in ["relative/aviary", "/a\"b", "/a$b", "/a`b", "/a\nb"] {
            #expect(throws: ShimError.self) {
                try ShimInstaller(home: home, command: bad).install(shell: .zsh)
            }
        }
        let broken = "x\n# >>> aviary >>>\nno end\n"
        try put(broken, home + "/.zshrc")
        #expect(throws: ShimError.self) {
            try ShimInstaller(home: home, command: command).install(shell: .zsh)
        }
        #expect(text(home + "/.zshrc") == broken)
    }

    @Test func checkTellsInstalledShadowedAndMissing() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = ShimInstaller(home: home, command: command)
        func fake(_ name: String, _ output: String) throws -> String {
            let path = home + "/" + name
            try put("#!/bin/sh\n\(output)\n", path)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        #expect(
            installer.check(
                shellPath: try fake("ok", "echo '\(home)/.aviary/bin/claude'"), command: "claude")
                == .installed)
        #expect(
            installer.check(
                shellPath: try fake("bad", "echo /usr/local/bin/claude"), command: "claude")
                == .shadowed(path: "/usr/local/bin/claude"))
        #expect(
            installer.check(shellPath: try fake("none", "exit 1"), command: "claude") == .missing)
        #expect(
            installer.check(shellPath: home + "/does-not-exist", command: "claude") == .missing)
        // A command that is no plain name never reaches the shell.
        #expect(
            installer.check(shellPath: try fake("any", "echo /x"), command: "a;b") == .missing)
    }

    /// A fake login shell that answers `command -v <name>` from its fourth word: the shim for
    /// claude and another program for codex.
    func fakeShell(home: String) throws -> String {
        let path = home + "/fake-shell"
        try put(
            """
            #!/bin/sh
            case "$4" in
              *" claude") echo '\(home)/.aviary/bin/claude' ;;
              *" codex") echo /opt/homebrew/bin/codex ;;
              *) exit 1 ;;
            esac
            """, path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    @Test func checkCoversEveryAgentCommand() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = ShimInstaller(
            home: home, command: command,
            agents: ShimAgent.load(folder: Self.bundledAgentsFolder))
        let results = installer.checkAll(shellPath: try fakeShell(home: home))
        #expect(results.map(\.command) == ["claude", "codex"])
        #expect(results.map(\.status) == [.installed, .shadowed(path: "/opt/homebrew/bin/codex")])
    }

    @Test func checkCommandReadsTheGivenAgentsFolder() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let shell = try fakeShell(home: sandbox.home)
        func run(_ arguments: [String]) async -> CLIResult {
            let captured = Captured(input: [])
            let context = CLIContext(
                homeDirectory: sandbox.home, currentDirectory: sandbox.home,
                environment: ["PATH": "/usr/bin:/bin"], physicalMemory: 1 << 34,
                temporaryDirectory: sandbox.temporary,
                writeOutput: { text in captured.output.withLock { $0 += text } },
                writeError: { text in captured.error.withLock { $0 += text } },
                readLine: { nil }, agentsFolder: Self.bundledAgentsFolder)
            let status = await AviaryCLI.run(arguments: arguments, context: context)
            return CLIResult(
                status: status, output: captured.output.withLock { $0 },
                error: captured.error.withLock { $0 })
        }
        let result = await run(["shims", "check", "--shell-path", shell])
        #expect(result.status == 1)
        #expect(result.output.contains("OK: claude in a login shell is the Aviary shim."))
        #expect(
            result.error.contains("Shadowed: codex in a login shell is /opt/homebrew/bin/codex"))
        let dry = await run(["shims", "remove"])
        #expect(dry.output.contains("~/.aviary/bin/codex"))
    }

    @Test func commandNeedsYesToWrite() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let args = ["shims", "install", "--shell", "zsh", "--command", command]
        let dry = await sandbox.run(args)
        #expect(dry.status == ExitStatus.valid)
        #expect(dry.output.contains("--yes"))
        #expect(!FileManager.default.fileExists(atPath: sandbox.home + "/.aviary/bin"))
        let real = await sandbox.run(args + ["--yes"])
        #expect(real.status == ExitStatus.valid)
        #expect(FileManager.default.fileExists(atPath: sandbox.home + "/.aviary/bin/claude"))
        let removed = await sandbox.run(["shims", "remove", "--yes"])
        #expect(removed.status == ExitStatus.valid)
        #expect(!FileManager.default.fileExists(atPath: sandbox.home + "/.aviary/bin/claude"))
        let bad = await sandbox.run(["shims", "install", "--shell", "tcsh"])
        #expect(bad.status == ExitStatus.usage)
    }
}
