import AviaryKit
import Foundation
import Testing

@testable import aviary

/// `aviary context <run> files` and `show` (context plan, stage 3).
@Suite(.serialized) struct ContextFilesCommandTests {
    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["context"] + words) as? ContextUseCommand)
        return await command.perform(in: world.context, services: world.services())
    }

    private func world(
        files: [ContextEntryListing] = [], replies: [String: ContextFileReply] = [:]
    ) throws -> RunWorld {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.contextListing = ContextFilesReply(entries: files)
            $0.contextFileReplies = replies
        }
        return world
    }

    private let entries = [
        ContextEntryListing(
            id: "memory", title: "Memory", base: .workspace, folder: true, status: .ok,
            files: [
                ContextFileItem(name: "CLAUDE.md", size: 1234),
                ContextFileItem(name: "notes/a.md", size: 7),
            ]),
        ContextEntryListing(
            id: "settings", title: "Settings", base: .home, folder: false, status: .notFound,
            files: []),
    ]

    @Test func theTableListsEntriesStatesAndFiles() async throws {
        let world = try world(files: entries)
        #expect(try await perform(["r1", "files"], world: world) == ExitStatus.valid)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines[1].hasPrefix("memory"))
        #expect(lines[1].hasSuffix("ok"))
        #expect(lines[2].contains("0  CLAUDE.md"))
        #expect(lines[2].hasSuffix("1,234 bytes"))
        #expect(lines[3].contains("1  notes/a.md"))
        #expect(lines[4].hasPrefix("settings"))
        #expect(lines[4].hasSuffix("not there"))
        #expect(lines.count == 5)
        #expect(world.daemon.eventsFake.withLock { $0.contextFilesAsked }.map(\.runId) == ["r1"])
    }

    @Test func filesJSONIsTheReply() async throws {
        let world = try world(files: entries)
        #expect(try await perform(["r1", "files", "--json"], world: world) == ExitStatus.valid)
        let decoded = try JSONDecoder().decode(
            ContextFilesReply.self, from: Data(world.stdout.utf8))
        #expect(decoded == ContextFilesReply(entries: entries))
    }

    @Test func showMakesControlCharactersHarmless() async throws {
        let world = try world(replies: [
            "memory/0": ContextFileReply(
                text: "a\u{1B}[31mred\rb\tc\nd\u{202E}", size: 20, truncated: false)
        ])
        #expect(try await perform(["r1", "show", "memory"], world: world) == ExitStatus.valid)
        #expect(world.stdout == "a\u{FFFD}[31mred\u{FFFD}b\tc\nd\u{FFFD}\n")
        #expect(world.stderr.isEmpty)
        let asked = world.daemon.eventsFake.withLock { $0.contextFileAsked }
        #expect(asked == [ContextFileRequest(runId: "r1", entry: "memory", index: 0)])
    }

    @Test func showSendsTheNumber() async throws {
        let world = try world(replies: [
            "memory/1": ContextFileReply(text: "x", size: 1, truncated: false)
        ])
        #expect(try await perform(["r1", "show", "memory", "1"], world: world) == ExitStatus.valid)
        #expect(world.stdout == "x\n")
    }

    @Test func aTruncatedFileSaysSoOnStandardError() async throws {
        let world = try world(replies: [
            "memory/0": ContextFileReply(text: "abcd", size: 900, truncated: true)
        ])
        #expect(try await perform(["r1", "show", "memory"], world: world) == ExitStatus.valid)
        #expect(world.stdout == "abcd\n")
        #expect(world.stderr == "Showing the first 4 of 900 bytes.\n")
    }

    @Test func showJSONKeepsControlCharactersEscaped() async throws {
        let world = try world(replies: [
            "memory/0": ContextFileReply(text: "a\u{1B}b", size: 3, truncated: false)
        ])
        #expect(
            try await perform(["r1", "show", "memory", "--json"], world: world)
                == ExitStatus.valid)
        #expect(!world.stdout.contains("\u{1B}"))
        let decoded = try JSONDecoder().decode(
            ContextFileReply.self, from: Data(world.stdout.utf8))
        #expect(decoded.text == "a\u{1B}b")
    }

    @Test func anUnknownEntryShowsTheDaemonsError() async throws {
        let world = try world()
        #expect(try await perform(["r1", "show", "nope"], world: world) == ExitStatus.usage)
        #expect(world.stderr.contains("No such entry."))
        #expect(world.stdout.isEmpty)
    }

    @Test func badArgumentsAreRefusedBeforeTheDaemonIsAsked() async throws {
        let world = try world()
        #expect(try await perform(["r1", "show"], world: world) == ExitStatus.usage)
        #expect(try await perform(["r1", "show", "m", "x"], world: world) == ExitStatus.usage)
        #expect(try await perform(["r1", "files", "m"], world: world) == ExitStatus.usage)
        #expect(world.daemon.eventsFake.withLock { $0.contextFileAsked.isEmpty })
    }
}
