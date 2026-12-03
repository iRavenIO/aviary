import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

private final class FakeHistory: FileHistoryClient, @unchecked Sendable {
    var versions: [FileVersion] = []
    var truncated = false
    var fail = false
    private(set) var requests: [FileHistoryRequest] = []
    private(set) var diffRequests: [FileVersionDiffRequest] = []

    func fileHistory(_ request: FileHistoryRequest) async throws -> FileHistoryReply {
        requests.append(request)
        if fail { throw AviaryError(.internal, message: "down") }
        return FileHistoryReply(versions: versions, truncated: truncated)
    }

    func fileVersionDiff(_ request: FileVersionDiffRequest) async throws -> FileDiffReply {
        diffRequests.append(request)
        return FileDiffReply(path: request.path, hunks: [])
    }
}

@MainActor @Suite struct FileHistoryModelTests {
    private static func micros(_ seconds: Double) -> EpochMicroseconds {
        EpochMicroseconds(seconds * 1_000_000)
    }

    private static func version(
        _ path: String, _ seq: Int, at seconds: Double, op: String = "change", stored: Bool = true
    ) -> FileVersion {
        FileVersion(
            path: path, seq: seq, ts: micros(seconds), op: op, size: 10, stored: stored)
    }

    private static func call(
        _ id: Int, _ tool: String, path: String, seconds: Double, content: String = "x"
    ) -> Event {
        let input = "{\"file_path\":\"\(path)\",\"content\":\"\(content)\"}"
        return TraceViewTests.event(
            id, .tool, seconds: seconds, toolUseId: "u\(id)", status: .running,
            summary: "\(tool) \(path)",
            ["phase": .string("call"), "tool": .string(tool), "input": .string(input)])
    }

    @Test func aVersionLinksToTheToolCallThatHoldsItsTime() async {
        let client = FakeHistory()
        client.versions = [
            Self.version("src/a.swift", 1, at: 10.4, op: "create"),
            Self.version("src/a.swift", 2, at: 50),
        ]
        let model = FileHistoryModel(runId: "r", path: "src/a.swift", client: client)
        let events = [
            Self.call(1, "Write", path: "/home/u/proj/src/a.swift", seconds: 10),
            Self.call(2, "Edit", path: "/home/u/proj/src/a.swift", seconds: 49.5),
        ]
        await model.load(events: events)
        #expect(model.rows.map(\.tool) == ["Write", "Edit"])
        #expect(model.rows.map(\.op) == ["create", "change"])
        #expect(model.rows.map(\.toolEventId) == [1, 2])
        #expect(client.requests == [FileHistoryRequest(runId: "r", path: "src/a.swift")])
    }

    @Test func aVersionWithNoCallNamesNoTool() async {
        let client = FakeHistory()
        client.versions = [Self.version("b.txt", 1, at: 5)]
        let model = FileHistoryModel(runId: "r", path: "b.txt", client: client)
        await model.load(events: [])
        #expect(model.rows.count == 1)
        #expect(model.rows[0].tool == nil)
        #expect(model.rows[0].source == .watcher(seq: 1))
    }

    @Test func otherPathsAreLeftOut() async {
        let client = FakeHistory()
        client.versions = [Self.version("a.txt", 1, at: 5), Self.version("b.txt", 1, at: 6)]
        let model = FileHistoryModel(runId: "r", path: "a.txt", client: client)
        await model.load(events: [Self.call(1, "Write", path: "/p/b.txt", seconds: 6)])
        #expect(model.rows.map(\.path) == ["a.txt"])
    }

    @Test func aHomeMemoryFileComesFromToolCallsOnly() async throws {
        let client = FakeHistory()
        let path = "/home/u/.claude/memory/notes.md"
        let model = FileHistoryModel(runId: "r", path: path, client: client)
        let events = [
            Self.call(1, "Write", path: path, seconds: 30, content: "one"),
            Self.call(2, "Edit", path: "/home/u/other.md", seconds: 31),
            Self.call(3, "Write", path: path, seconds: 20, content: "zero"),
        ]
        await model.load(events: events)
        #expect(client.requests == [FileHistoryRequest(runId: "r", path: nil)])
        #expect(model.rows.map(\.toolEventId) == [3, 1])
        #expect(model.rows.allSatisfy { $0.source == .toolCall })
        let first = try #require(model.rows.first)
        await model.toggle(first)
        guard case .ready = model.diffs[first.id] else {
            Issue.record("no diff")
            return
        }
        #expect(client.diffRequests.isEmpty)
    }

    @Test func aWorkspaceMemoryFileByAbsolutePathMatchesItsVersions() async {
        let client = FakeHistory()
        client.versions = [Self.version("CLAUDE.md", 1, at: 5, op: "create")]
        let model = FileHistoryModel(runId: "r", path: "/home/u/proj/CLAUDE.md", client: client)
        await model.load(events: [
            Self.call(1, "Write", path: "/home/u/proj/CLAUDE.md", seconds: 5)
        ])
        #expect(model.rows.count == 1)
        #expect(model.rows[0].source == .watcher(seq: 1))
        #expect(model.rows[0].tool == "Write")
    }

    @Test func openingAVersionAsksForItsDiffOnce() async throws {
        let client = FakeHistory()
        client.versions = [Self.version("a.txt", 2, at: 5)]
        let model = FileHistoryModel(runId: "r", path: "a.txt", client: client)
        await model.load(events: [])
        let row = try #require(model.rows.first)
        await model.toggle(row)
        await model.toggle(row)
        await model.toggle(row)
        #expect(client.diffRequests == [FileVersionDiffRequest(runId: "r", path: "a.txt", seq: 2)])
        #expect(model.expanded.contains(row.id))
    }

    @Test func aVersionWithNoStoredContentHasNoDiffCall() async throws {
        let client = FakeHistory()
        client.versions = [Self.version("big.bin", 1, at: 5, stored: false)]
        let model = FileHistoryModel(runId: "r", path: "big.bin", client: client)
        await model.load(events: [])
        let row = try #require(model.rows.first)
        await model.toggle(row)
        #expect(model.diffs[row.id] == .note(FileHistoryText.notStored))
        #expect(client.diffRequests.isEmpty)
    }

    @Test func aFailedCallSaysSoAndKeepsToolCalls() async {
        let client = FakeHistory()
        client.fail = true
        let model = FileHistoryModel(runId: "r", path: "/p/a.md", client: client)
        await model.load(events: [Self.call(1, "Write", path: "/p/a.md", seconds: 5)])
        #expect(model.failure == FileHistoryText.unavailable)
        #expect(model.rows.count == 1)
        #expect(model.isLoaded)
    }

    @Test func noClientIsUnavailableAndTruncationIsKept() async {
        let none = FileHistoryModel(runId: "r", path: "a", client: nil)
        await none.load(events: [])
        #expect(none.failure == FileHistoryText.unavailable)
        let client = FakeHistory()
        client.truncated = true
        let model = FileHistoryModel(runId: "r", path: "a", client: client)
        await model.load(events: [])
        #expect(model.truncated)
        #expect(model.failure == nil)
    }

    @Test func rowsAreInTimeOrderAndTheWordsAreFixed() async {
        let client = FakeHistory()
        client.versions = [
            Self.version("a", 2, at: 9, op: "delete"), Self.version("a", 1, at: 3, op: "create"),
        ]
        let model = FileHistoryModel(runId: "r", path: "a", client: client)
        await model.load(events: [])
        #expect(model.rows.map(\.op) == ["create", "delete"])
        #expect(model.badge(of: model.rows[0]) == .added)
        #expect(model.badge(of: model.rows[1]) == .deleted)
        #expect(FileHistoryText.op("change") == "changed")
    }
}
