import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Design C72: at a run's end the memory of the saved state is offered as proposals, through
/// `RunCoordinatorParts.memoryOffer`. Fakes only; nothing here touches a real home.
@Suite struct RunMemoryOfferTests {
    final class Calls: Sendable {
        let list = Mutex<[(RunID, String, String)]>([])
        var count: Int { list.withLock { $0.count } }
    }

    private func world(_ calls: Calls, notes: [String] = ["2 memory changes wait for review."])
        -> World
    {
        World(
            persist: RunStateTests.persist,
            memoryOffer: { run, project, agent in
                calls.list.withLock { $0.append((run, project, agent)) }
                return notes
            })
    }

    @Test func aSavedRunOffersItsMemoryOnce() async throws {
        let calls = Calls()
        let w = world(calls)
        let end = try await RunStateTests.runAndSave(w, "saved", code: 4)
        #expect(end == .completed(code: 4, signal: 0))
        let run = try #require(w.onlyRun)
        let seen = calls.list.withLock { $0 }
        #expect(seen.count == 1)
        #expect(seen.first?.0 == run.id)
        #expect(seen.first?.1 == run.projectId)
        #expect(seen.first?.2 == "claude-code")
        #expect(
            await w.coordinator.notes(for: run.id).contains("2 memory changes wait for review."))
    }

    /// A failure to offer is a note; the run ends as it would have.
    @Test func aFailedOfferDoesNotChangeTheEnd() async throws {
        let calls = Calls()
        let failed = "The memory of this run could not be offered to its memory links."
        let w = world(calls, notes: [failed])
        let end = try await RunStateTests.runAndSave(w, "saved", code: 0)
        #expect(end == .completed(code: 0, signal: 0))
        let run = try #require(w.onlyRun)
        #expect(await w.coordinator.notes(for: run.id).contains(failed))
        #expect(RunStateTests.storedBytes(w) != nil)
    }

    /// Security negative: a save the guest refuses stores nothing, so nothing is offered from
    /// a state that was not checked and kept.
    @Test func aRefusedSaveOffersNothing() async throws {
        let calls = Calls()
        let w = world(calls)
        w.vms.script.withLock {
            $0.collectFrames = RunStateTests.frames("x")
            $0.collectAnswer = "refused"
        }
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(calls.count == 0)
    }

    /// An agent that keeps no state offers nothing.
    @Test func noStateNoOffer() async throws {
        let calls = Calls()
        let w = World(memoryOffer: { run, project, agent in
            calls.list.withLock { $0.append((run, project, agent)) }
            return []
        })
        let started = try await w.startRunning()
        w.agentExits(code: 0)
        _ = await w.coordinator.end(of: started.runId)
        #expect(calls.count == 0)
    }
}
