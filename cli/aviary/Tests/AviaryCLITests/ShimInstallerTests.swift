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
        // B8: absent `.bash_profile` is made to source `.bashrc`.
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
            installer.check(shellPath: try fake("ok", "echo '\(home)/.aviary/bin/claude'"))
                == .installed)
        #expect(
            installer.check(shellPath: try fake("bad", "echo /usr/local/bin/claude"))
                == .shadowed(path: "/usr/local/bin/claude"))
        #expect(installer.check(shellPath: try fake("none", "exit 1")) == .missing)
        #expect(installer.check(shellPath: home + "/does-not-exist") == .missing)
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
