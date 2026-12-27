import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import Testing

@testable import aviaryd

/// `runMemory`: memory files only, capped, with where they came from. Every test works in
/// a temporary folder; nothing here touches the real `~/.aviary` or Application Support.
@Suite struct LiveRunMemoryTests {
    private final class Place: @unchecked Sendable {
        let base: String
        let database: AviaryDatabase
        let memory: LiveMemory
        let ids = ULIDGenerator()

        init() throws {
            let raw = NSTemporaryDirectory() + "aviary-run-memory-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
            base = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
            try FileManager.default.createDirectory(
                atPath: base + "/data", withIntermediateDirectories: true)
            database = try AviaryDatabase(
                folder: try DataFolder.open(home: URL(fileURLWithPath: base + "/home")))
            memory = LiveMemory(
                database: database, dataRoot: base + "/data", agentIds: ["claude-code"],
                places: { _ in
                    MemoryAgentPlaces(
                        persist: ["~/.claude"],
                        memoryPaths: [".claude/CLAUDE.md", ".claude/memory"])
                }, now: { 5 })
        }

        /// A project and `count` runs of it; each starts one second after the one before.
        func runs(_ count: Int) async throws -> [RunID] {
            let made = (0..<count).map { _ in RunID(generator: ids) }
            try await database.write { [made] db in
                try db.insertProject(
                    Project(
                        id: "p-a", path: "/work/p-a", name: "p", configValid: true, createdAt: 1))
                for (index, id) in made.enumerated() {
                    try db.insertRun(
                        Run(
                            id: id, projectId: "p-a", agentId: "claude-code", state: .completed,
                            startedAt: EpochMicroseconds(1_000_000 * (index + 1)), cwd: "/work/p-a",
                            profile: "default", filesystemMode: .isolated, guestUser: .agent,
                            networkMode: .allowlist, changeApply: .manual))
                }
            }
            return made
        }

        /// Saves a state at `savedAt` seconds with these files.
        func save(_ files: [(String, Data)], at savedAt: TimeInterval) throws {
            let save = try AgentStateStore(storageRoot: base + "/data").beginSave(
                projectID: "p-a", agentID: "claude-code", persist: ["~/.claude"],
                now: Date(timeIntervalSince1970: savedAt))
            var total: UInt64 = 0
            for (path, bytes) in files {
                try save.file(
                    AgentStateFileHeader(path: path, mode: 0o600, byteCount: UInt64(bytes.count)))
                try save.bytes(bytes)
                total += UInt64(bytes.count)
            }
            _ = try save.finish(count: UInt64(files.count), totalBytes: total)
        }

        /// The same memory service with a reader of a running VM.
        func memory(live: any RunLiveFileReading) -> LiveMemory {
            LiveMemory(
                database: database, dataRoot: base + "/data", agentIds: ["claude-code"],
                places: { _ in
                    MemoryAgentPlaces(
                        persist: ["~/.claude"],
                        memoryPaths: [".claude/CLAUDE.md", ".claude/memory"],
                        liveEntries: [
                            MemoryLiveEntry(id: "user-memory", path: ".claude/CLAUDE.md"),
                            MemoryLiveEntry(id: "auto-memory", path: ".claude/projects"),
                        ])
                }, now: { 5 }, live: live)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(atPath: base)
        }
    }

    @Test func onlyMemoryPathsAreReturnedAndTheSourceNamesTheSavingRun() async throws {
        let place = try Place()
        let runs = try await place.runs(5)
        // Saved 4.5 seconds after the epoch: after run 4 started, before run 5.
        try place.save(
            [
                (".claude/CLAUDE.md", Data("use pnpm\n".utf8)),
                (".claude/memory/a.md", Data("a".utf8)),
                (".claude/settings.json", Data("{}".utf8)),
                (".claude/memory/b.txt", Data("not markdown".utf8)),
            ], at: 4.5)
        let reply = try await place.memory.runMemory(runs[4])
        #expect(Set(reply.files.map(\.path)) == [".claude/CLAUDE.md", ".claude/memory/a.md"])
        #expect(reply.source == RunMemorySource(kind: .earlierRun, runNumber: 4, runCount: 5))
        let again = try await place.memory.runMemory(runs[3])
        #expect(again.source == RunMemorySource(kind: .thisRun, runNumber: 4, runCount: 5))
        await place.remove()
    }

    @Test func aRunWithNoSavedStateGetsTheEmptyReply() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        let reply = try await place.memory.runMemory(runs[0])
        #expect(reply == .empty)
        await place.remove()
    }

    /// Security negative: a path that climbs out of the memory folders cannot be saved, so the
    /// reply never carries it (the reader's own tests refuse a hand-made state with one). A
    /// Markdown file outside the memory paths is never returned either.
    @Test func noFileOutsideTheMemoryPathsIsReturned() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        #expect(throws: (any Error).self) {
            try place.save([(".claude/memory/../../.ssh/id.md", Data("secret".utf8))], at: 2)
        }
        try place.save(
            [
                (".claude/other/notes.md", Data("secret".utf8)),
                (".claude/memory/ok.md", Data("fine".utf8)),
            ], at: 2)
        let reply = try await place.memory.runMemory(runs[0])
        #expect(reply.files.map(\.path) == [".claude/memory/ok.md"])
        #expect(!reply.files.contains { $0.text.contains("secret") })
        await place.remove()
    }

    @Test func eachFileAndTheTotalAreCapped() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        let big = Data(repeating: 0x61, count: 300 << 10)
        var files: [(String, Data)] = []
        for index in 0..<9 { files.append((".claude/memory/f\(index).md", big)) }
        try place.save(files, at: 2)
        let reply = try await place.memory.runMemory(runs[0])
        #expect(reply.files.allSatisfy { $0.text.utf8.count <= RunMemoryLimits.maxFileBytes })
        #expect(reply.files.allSatisfy { $0.truncated && $0.sizeBytes == Int64(big.count) })
        let total = reply.files.reduce(0) { $0 + $1.text.utf8.count }
        #expect(total <= RunMemoryLimits.maxTotalBytes)
        #expect(reply.files.count == 8)
        #expect(reply.notes.count == 1)
        await place.remove()
    }

    @Test func anUnknownRunIsRefused() async throws {
        let place = try Place()
        _ = try await place.runs(1)
        await #expect(throws: AviaryError.self) {
            _ = try await place.memory.runMemory(RunID(generator: ULIDGenerator()))
        }
        await place.remove()
    }

    /// A fake VM reader: `running` says if the run is live; `fails` makes the listing throw.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Set<String>?
        func set(_ new: Set<String>?) { lock.withLock { value = new } }
        var only: Set<String>? { lock.withLock { value } }
    }

    private struct FakeVM: RunLiveFileReading {
        var running: Bool
        var fails = false
        var big = false
        var crowded = false

        func isRunning(_ run: RunID) async -> Bool { running }

        let seen = Seen()

        func contextFiles(runId: RunID, only: Set<String>?) async throws(AviaryError)
            -> ContextFilesReply
        {
            seen.set(only)
            if fails { throw AviaryError(.invalidState, message: "The run is paused.") }
            return ContextFilesReply(entries: [
                ContextEntryListing(
                    id: "user-memory", title: "User memory", base: .home, folder: false,
                    status: .ok, files: [ContextFileItem(name: "", size: 5)]),
                ContextEntryListing(
                    id: "auto-memory", title: "Auto memory", base: .home, folder: true,
                    status: .ok,
                    files: crowded
                        ? (0..<70).map { ContextFileItem(name: "p/a/f\($0).md", size: 1) }
                            + [ContextFileItem(name: "p/memory/m.md", size: 1)]
                        : [
                            ContextFileItem(name: "p/memory/a.md", size: 3),
                            ContextFileItem(name: "p/session.jsonl", size: 9),
                        ]),
                ContextEntryListing(
                    id: "user-settings", title: "Settings", base: .home, folder: false,
                    status: .ok, files: [ContextFileItem(name: "", size: 2)]),
            ])
        }

        func readContextFile(
            runId: RunID, entry: String, index: Int
        ) async throws(AviaryError) -> ContextFileReply {
            let text = big ? String(repeating: "a", count: 300 << 10) : "live \(entry)"
            return ContextFileReply(text: text, size: text.utf8.count, truncated: false)
        }
    }

    @Test func aRunningRunReadsItsMemoryFromTheVm() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        try place.save([(".claude/CLAUDE.md", Data("saved".utf8))], at: 2)
        let reply = try await place.memory(live: FakeVM(running: true)).runMemory(runs[0])
        #expect(reply.live == true)
        #expect(reply.source == nil)
        #expect(
            reply.files.map(\.path) == [".claude/CLAUDE.md", ".claude/projects/p/memory/a.md"])
        #expect(reply.files.first?.text == "live user-memory")
        await place.remove()
    }

    @Test func aLiveFileIsCappedAtTheSavedLimit() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        let reply = try await place.memory(live: FakeVM(running: true, big: true))
            .runMemory(runs[0])
        #expect(reply.files.allSatisfy { $0.text.utf8.count <= RunMemoryLimits.maxFileBytes })
        #expect(reply.files.allSatisfy { $0.truncated })
        await place.remove()
    }

    @Test func anEndedRunKeepsTheSavedMemory() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        try place.save([(".claude/CLAUDE.md", Data("saved".utf8))], at: 2)
        let reply = try await place.memory(live: FakeVM(running: false)).runMemory(runs[0])
        #expect(reply.live != true)
        #expect(reply.files.map(\.text) == ["saved"])
        #expect(reply.source != nil)
        await place.remove()
    }

    @Test func aFailingVmReadGivesANoteNotAnError() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        let reply = try await place.memory(live: FakeVM(running: true, fails: true))
            .runMemory(runs[0])
        #expect(reply.files.isEmpty)
        #expect(reply.notes == [LiveMemory.liveFailedNote])
        await place.remove()
    }

    /// A paused run refuses the VM read; the saved memory is shown with a note.
    @Test func aFailingVmReadFallsBackToTheSavedMemory() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        try place.save([(".claude/CLAUDE.md", Data("saved".utf8))], at: 2)
        let reply = try await place.memory(live: FakeVM(running: true, fails: true))
            .runMemory(runs[0])
        #expect(reply.files.map(\.text) == ["saved"])
        #expect(reply.live != true)
        #expect(reply.notes.contains(LiveMemory.liveFailedNote))
        await place.remove()
    }

    /// Only the memory entries are listed, not every context entry.
    @Test func theVmListsOnlyTheMemoryEntries() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        let vm = FakeVM(running: true)
        _ = try await place.memory(live: vm).runMemory(runs[0])
        #expect(vm.seen.only == ["user-memory", "auto-memory"])
        await place.remove()
    }

    /// Files of a `memory/` folder are asked first, so the cap never drops them.
    @Test func memoryFolderFilesComeFirstUnderTheCap() async throws {
        let place = try Place()
        let runs = try await place.runs(1)
        let reply = try await place.memory(live: FakeVM(running: true, crowded: true))
            .runMemory(runs[0])
        #expect(reply.files.map(\.path).contains(".claude/projects/p/memory/m.md"))
        #expect(reply.files.count <= LiveMemory.maxLiveFiles)
        #expect(reply.notes.contains { $0.contains("many files") })
        await place.remove()
    }
}
