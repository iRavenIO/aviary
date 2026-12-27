import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation
import Testing

@testable import aviaryd

/// `runTools`: a choice is saved for a run that can start its
/// agent again, refused for an ended run, and read back. Every test works in a temporary
/// folder; nothing here touches the real `~/.aviary` or Application Support.
@Suite struct LiveRunToolsTests {
    private final class Place: @unchecked Sendable {
        let base: String
        let database: AviaryDatabase
        let tools: LiveRunTools
        let store: FileRunToolStore
        let ids = ULIDGenerator()

        init() throws {
            let raw = NSTemporaryDirectory() + "aviary-run-tools-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
            base = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
            database = try AviaryDatabase(
                folder: try DataFolder.open(home: URL(fileURLWithPath: base + "/home")))
            store = FileRunToolStore(directory: base + "/run-tools")
            tools = LiveRunTools(database: database, store: store)
        }

        func run(_ state: RunState) async throws -> RunID {
            let id = RunID(generator: ids)
            try await database.write { [id] db in
                if try db.project(id: "p-a") == nil {
                    try db.insertProject(
                        Project(
                            id: "p-a", path: "/work/p-a", name: "p", configValid: true,
                            createdAt: 1))
                }
                try db.insertRun(
                    Run(
                        id: id, projectId: "p-a", agentId: "claude-code", state: state,
                        startedAt: 1_000_000, cwd: "/work/p-a", profile: "default",
                        filesystemMode: .isolated, guestUser: .agent, networkMode: .allowlist,
                        changeApply: .manual))
            }
            return id
        }
    }

    @Test func aChoiceIsSavedForALiveRunAndReadBack() async throws {
        let place = try Place()
        let id = try await place.run(.running)
        let saved = try await place.tools.apply(
            RunToolsRequest(runId: id.rawValue, disabledMcp: ["notion", "github"]))
        #expect(saved.disabledMcp == ["github", "notion"])
        let read = try await place.tools.apply(RunToolsRequest(runId: id.rawValue))
        #expect(read.disabledMcp == ["github", "notion"])
        // What the next start reads.
        #expect(place.store.disabledMcp(run: id.rawValue) == ["github", "notion"])
    }

    @Test func anEndedRunRefusesASaveButStillReads() async throws {
        let place = try Place()
        for state in [RunState.completed, .failed, .interrupted] {
            let id = try await place.run(state)
            await #expect(throws: AviaryError.self) {
                try await place.tools.apply(
                    RunToolsRequest(runId: id.rawValue, disabledMcp: ["github"]))
            }
            #expect(place.store.disabledMcp(run: id.rawValue) == [])
            let read = try await place.tools.apply(RunToolsRequest(runId: id.rawValue))
            #expect(read.disabledMcp == [])
        }
    }

    @Test func anUnknownRunIsNotFound() async throws {
        let place = try Place()
        let id = RunID(generator: place.ids)
        do {
            _ = try await place.tools.apply(
                RunToolsRequest(runId: id.rawValue, disabledMcp: ["a"]))
            Issue.record("expected a refusal")
        } catch {
            #expect(error.code == .notFound)
        }
    }

    @Test func anEmptyListClearsTheChoice() async throws {
        let place = try Place()
        let id = try await place.run(.paused)
        _ = try await place.tools.apply(RunToolsRequest(runId: id.rawValue, disabledMcp: ["a"]))
        let cleared = try await place.tools.apply(
            RunToolsRequest(runId: id.rawValue, disabledMcp: []))
        #expect(cleared.disabledMcp == [])
        #expect(place.store.disabledMcp(run: id.rawValue) == [])
    }
}
