import AviaryKit
import Foundation
import Testing

@testable import aviary

/// Desktop SSH plan, D7: `aviary desktop`. The home folder is the RunWorld's temporary one.
@Suite(.serialized) struct DesktopCommandTests {
    private func enable(
        _ world: RunWorld, arguments: [String], interactive: Bool, answers: [String] = []
    ) async throws -> Int32 {
        var context = world.context
        context.interactive = interactive
        let lines = Lines(answers)
        context.readLine = { lines.next() }
        let command = try #require(
            try AviaryCommand.parseAsRoot(["desktop", "enable"] + arguments)
                as? DesktopCommand.Enable)
        return await command.perform(
            in: context, services: world.services(), executable: "/Applications/Aviary.app/bin/aviary")
    }

    private func world() throws -> RunWorld {
        let world = try RunWorld()
        world.daemon.sshFake { $0.keyPath = "/data/ssh/id_ed25519" }
        return world
    }

    private func exists(_ world: RunWorld, _ path: String) -> Bool {
        FileManager.default.fileExists(atPath: world.home + path)
    }

    @Test func yesEnablesAndPrintsTheLastStep() async throws {
        let world = try world()
        #expect(try await enable(world, arguments: ["--yes"], interactive: false) == 0)
        let config = try String(contentsOfFile: world.home + "/.aviary/ssh/config", encoding: .utf8)
        #expect(config.hasPrefix("# Aviary Desktop run."))
        #expect(config.contains("Host aviary\n"))
        #expect(config.contains("ssh-proxy desktop"))
        #expect(world.stdout.contains("~/.ssh/config"))
        #expect(world.stdout.contains(DesktopCommand.lastStep))
    }

    /// Negative: with no terminal and no --yes nothing is written.
    @Test func withoutATerminalAndWithoutYesItRefuses() async throws {
        let world = try world()
        #expect(try await enable(world, arguments: [], interactive: false, answers: ["y"]) == 64)
        #expect(!exists(world, "/.ssh/config"))
        #expect(!exists(world, "/.aviary/ssh/config"))
    }

    @Test func theAnswerDecides() async throws {
        let no = try world()
        #expect(try await enable(no, arguments: [], interactive: true, answers: ["n"]) == 0)
        #expect(!exists(no, "/.ssh/config"))
        #expect(no.stdout.contains("Nothing was changed."))
        let empty = try world()
        #expect(try await enable(empty, arguments: [], interactive: true) == 0)
        #expect(!exists(empty, "/.ssh/config"))
        let yes = try world()
        #expect(try await enable(yes, arguments: [], interactive: true, answers: ["y"]) == 0)
        #expect(exists(yes, "/.ssh/config"))
    }

    /// Negative: a refused symlink makes the command fail and writes nothing.
    @Test func aBadSymlinkFailsTheCommand() async throws {
        let world = try world()
        try FileManager.default.createDirectory(
            atPath: world.home + "/.ssh", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: world.home + "/.ssh/config", withDestinationPath: "/dev/null")
        #expect(try await enable(world, arguments: ["--yes"], interactive: false) == 70)
        #expect(!exists(world, "/.aviary/ssh/config"))
        #expect(world.stderr.contains("symbolic link"))
    }

    @Test func statusAndDisableThroughTheCommandLine() async throws {
        let world = try world()
        _ = try await enable(world, arguments: ["--yes"], interactive: false)
        for (word, expected) in [("status", "enabled"), ("disable", "Disabled."), ("status", "not enabled")] {
            let command = try #require(
                try AviaryCommand.parseAsRoot(["desktop", word]) as? any ContextCommand)
            let before = world.stdout
            #expect(await command.perform(in: world.context) == 0)
            #expect(world.stdout.dropFirst(before.count).hasPrefix(expected))
        }
    }

    @Test func theHelpNamesTheThreeCommands() throws {
        let help = DesktopCommand.helpMessage()
        for word in ["enable", "disable", "status"] { #expect(help.contains(word)) }
    }
}

private final class Lines: @unchecked Sendable {
    private var items: [String]
    private let lock = NSLock()
    init(_ items: [String]) { self.items = items }
    func next() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return items.isEmpty ? nil : items.removeFirst()
    }
}
