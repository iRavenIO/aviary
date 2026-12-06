import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The answer the run list carries (ruling E81, protocol 37): whether a resume of an ended run
/// would be refused now, with the same message `start` gives, and without starting anything.
@Suite struct RunResumeRefusalTests {
    typealias R = RunResumeTests

    /// The message `start` refuses the resume of `id` with.
    static func startRefusal(_ w: World, _ id: RunID) async -> String? {
        do {
            _ = try await w.coordinator.start(R.resuming(w, id.rawValue))
            return nil
        } catch {
            return error.message
        }
    }

    static func removeState(_ w: World, _ id: RunID) throws {
        let store = try #require(w.workspaces.agentStates)
        let projectId = try #require(w.records.run(id)?.projectId)
        let file = URL(fileURLWithPath: store.storageRoot)
            .appendingPathComponent("projects/\(projectId)/agent-state/claude-code/state.bin")
        try FileManager.default.removeItem(at: file)
    }

    /// The owner's case: a failed run, and no state of the project was ever saved.
    @Test func aFailedRunWithoutASavedStateIsRefusedWithTheStartMessage() async throws {
        let w = R.world()
        let first = try await R.firstRun(w, files: [".claude/notes"])
        try Self.removeState(w, first)
        var failed = try #require(w.records.run(first))
        failed.state = .failed
        w.records.seed(failed)
        let before = w.records.runs.count
        let refusals = await w.coordinator.resumeRefusals([failed])
        // Nothing was started by the check.
        #expect(w.records.runs.count == before)
        let message = try #require(refusals[first])
        #expect(
            message
                == "The run \(first.rawValue) cannot be resumed: no agent state of this project "
                + "is saved.")
        #expect(await Self.startRefusal(w, first) == message)
    }

    @Test func aRunWithAStateAndAStoredSessionHasNoRefusal() async throws {
        let w = R.world()
        let first = try await R.firstRun(
            w, files: [".claude/projects/-work/\(R.session).jsonl"])
        let row = try #require(w.records.run(first))
        #expect(row.agentSessionId == R.session)
        #expect(await w.coordinator.resumeRefusals([row]).isEmpty)
        // The start agrees.
        let started = try await w.coordinator.start(R.resuming(w, first.rawValue))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// A live run is not answered at all: the app attaches to it, it does not resume it.
    @Test func aLiveRunIsLeftOut() async throws {
        let w = R.world()
        w.vms.script.withLock { $0.collectFrames = R.frames([".claude/notes"]) }
        let live = try await w.startRunning()
        let row = try #require(w.records.run(live.runId))
        #expect(await w.coordinator.resumeRefusals([row]).isEmpty)
        // A row that says ended while the coordinator still holds the session is refused.
        var ended = row
        ended.state = .completed
        let refusals = await w.coordinator.resumeRefusals([ended])
        #expect(
            refusals[live.runId]
                == "The run \(live.runId.rawValue) cannot be resumed: it is still running.")
        w.agentExits()
        _ = await w.coordinator.end(of: live.runId)
    }

    @Test func undecidedChangesAreRefusedWithTheStartMessage() async throws {
        let w = R.world()
        let first = try await R.firstRun(w, files: [".claude/notes"])
        for status in [RunChangeStatus.pending, .partial] {
            var row = try #require(w.records.run(first))
            row.id = RunID(generator: ULIDGenerator())
            row.changeStatus = status
            w.records.seed(row)
            let message = try #require(await w.coordinator.resumeRefusals([row])[row.id])
            #expect(message.hasSuffix("cannot be resumed: its changes are not decided yet."))
            #expect(await Self.startRefusal(w, row.id) == message)
        }
    }

    /// Review M3 in the list: an older run without a stored session is refused, the newest is
    /// not; one call answers both.
    @Test func continueAfterALaterRunIsRefusedAndTheNewestIsNot() async throws {
        let w = R.world()
        let first = try await R.firstRun(w, files: [".claude/notes"])
        let later = try await R.firstRun(w, files: [".claude/notes"])
        let rows = [try #require(w.records.run(first)), try #require(w.records.run(later))]
        let refusals = await w.coordinator.resumeRefusals(rows)
        #expect(refusals[later] == nil)
        let message = try #require(refusals[first])
        #expect(message.hasSuffix("Resume the newest run instead."))
        #expect(await Self.startRefusal(w, first) == message)
    }

    @Test func noSessionAndNoContinueArgumentsIsRefusedWithTheStartMessage() async throws {
        let w = R.world(continueArgs: nil)
        let first = try await R.firstRun(w, files: [".claude/notes"])
        let row = try #require(w.records.run(first))
        let message = try #require(await w.coordinator.resumeRefusals([row])[first])
        #expect(
            message
                == "The run \(first.rawValue) cannot be resumed: it has no stored agent session.")
        #expect(await Self.startRefusal(w, first) == message)
    }

    @Test func anAgentThatKeepsNoStateIsRefusedWithTheStartMessage() async throws {
        let w = R.world()
        let first = try await R.firstRun(w, files: [".claude/notes"])
        let plain = World(resumeArgs: R.resume, continueArgs: ["--continue"])
        for row in w.records.runs { plain.records.seed(row) }
        let row = try #require(plain.records.run(first))
        let message = try #require(await plain.coordinator.resumeRefusals([row])[first])
        #expect(message.hasSuffix("cannot be resumed: this run keeps no agent state."))
        #expect(await Self.startRefusal(plain, first) == message)
    }
}
