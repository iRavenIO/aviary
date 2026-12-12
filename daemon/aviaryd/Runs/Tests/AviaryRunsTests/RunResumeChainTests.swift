import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Owner's rule of 11 December 2026: a chain of resumes has at most one live run, and a resume
/// goes on from the chain's newest ended run that has an agent session.
@Suite struct RunResumeChainTests {
    typealias R = RunResumeTests
    static let otherSession = "1b2c3d4e-5f60-4b7c-9d8e-0f1a2b3c4d5e"

    /// A copy of `base` as a later run of the chain, resuming `parent`.
    static func link(
        _ w: World, _ base: RunID, parent: RunID, state: RunState, started: Bool,
        session: String? = R.session
    ) throws -> Run {
        var row = try #require(w.records.run(base))
        row.id = RunID(generator: ULIDGenerator())
        row.resumeOf = parent.rawValue
        row.state = state
        row.startedAt = started ? row.startedAt ?? 1 : nil
        row.agentSessionId = session
        row.changeStatus = RunChangeStatus.none
        w.records.seed(row)
        return row
    }

    /// The owner's data: A ended, B resumed A and failed before it started, C resumed B and is
    /// paused. A resume of any of them starts nothing and answers with C.
    @Test func aResumeOfAnyRunOfAChainWithALiveRunAnswersWithIt() async throws {
        let w = R.world()
        let a = try await R.firstRun(w, files: [".claude/projects/-work/\(R.session).jsonl"])
        let b = try Self.link(w, a, parent: a, state: .failed, started: false)
        let c = try Self.link(w, a, parent: b.id, state: .paused, started: true)
        let before = w.records.runs.count
        for id in [a, b.id, c.id] {
            let answer = try await w.coordinator.start(R.resuming(w, id.rawValue))
            #expect(answer.liveRun, "\(id.rawValue)")
            #expect(answer.runId == c.id)
            #expect(answer.terminal == nil)
        }
        #expect(w.records.runs.count == before)
        // Play on the ended runs attaches; no refusal is listed for them.
        let rows = [try #require(w.records.run(a)), b]
        #expect(await w.coordinator.resumeRefusals(rows).isEmpty)
    }

    /// Two resumes of one chain at the same time start one run; the other answers with it.
    @Test func twoConcurrentResumesOfOneChainStartOneRun() async throws {
        let w = R.world()
        let a = try await R.firstRun(w, files: [".claude/projects/-work/\(R.session).jsonl"])
        // A wait after the check and before the run is stored: without the chain's
        // reservation the second resume would pass its check meanwhile.
        w.images.chooseDelay.withLock { $0 = .milliseconds(300) }
        let before = w.records.runs.count
        async let first = w.coordinator.start(R.resuming(w, a.rawValue))
        async let second = w.coordinator.start(R.resuming(w, a.rawValue))
        let answers = try await [first, second]
        #expect(w.records.runs.count == before + 1)
        let started = try #require(answers.first { !$0.liveRun })
        let attached = try #require(answers.first { $0.liveRun })
        #expect(attached.runId == started.runId)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// A resume of B, which failed before it started, goes on from A, its source.
    @Test func aRunThatFailedBeforeItStartedFallsBackToItsSource() async throws {
        let w = R.world()
        let a = try await R.firstRun(w, files: [".claude/projects/-work/\(R.session).jsonl"])
        let b = try Self.link(w, a, parent: a, state: .failed, started: false)
        let started = try await w.coordinator.start(R.resuming(w, b.id.rawValue))
        #expect(!started.liveRun)
        #expect(w.records.run(started.runId)?.resumeOf == a.rawValue)
        #expect(try R.argv(w, started.runId) == ["claude", "--resume", R.session, "--user"])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// A resume of A, when B resumed it and ended with its own session, goes on from B.
    @Test func aResumeOfAnOlderRunGoesOnFromTheNewestEndedRunWithASession() async throws {
        let w = R.world()
        let a = try await R.firstRun(w, files: [".claude/projects/-work/\(R.session).jsonl"])
        let b = try Self.link(
            w, a, parent: a, state: .interrupted, started: true, session: Self.otherSession)
        // A later run that failed before it started is skipped.
        _ = try Self.link(w, a, parent: b.id, state: .failed, started: false, session: nil)
        #expect(await w.coordinator.resumeRefusals([try #require(w.records.run(a))]).isEmpty)
        let started = try await w.coordinator.start(R.resuming(w, a.rawValue))
        #expect(w.records.run(started.runId)?.resumeOf == b.id.rawValue)
        #expect(
            try R.argv(w, started.runId) == ["claude", "--resume", Self.otherSession, "--user"])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func theTargetRuleAlone() async throws {
        let w = R.world()
        let base = try #require(w.records.run(try await R.firstRun(w, files: [".claude/notes"])))
        func row(_ parent: Run?, _ state: RunState, started: Bool, session: String?) -> Run {
            var run = base
            run.id = RunID(generator: ULIDGenerator())
            run.state = state
            run.resumeOf = parent?.id.rawValue
            run.startedAt = started ? 1 : nil
            run.agentSessionId = session
            return run
        }
        let a = row(nil, .interrupted, started: true, session: R.session)
        let b = row(a, .failed, started: false, session: R.session)
        #expect(RunCoordinator.resumeTarget([a, b], requested: b).id == a.id)
        let c = row(b, .completed, started: true, session: nil)
        // No session on the newest started run: the newest with a session wins.
        #expect(RunCoordinator.resumeTarget([a, b, c], requested: c).id == a.id)
        // No run started: the requested run walks back to the first.
        let x = row(nil, .failed, started: false, session: nil)
        let y = row(x, .failed, started: false, session: nil)
        #expect(RunCoordinator.resumeTarget([x, y], requested: y).id == x.id)
    }

    /// A start that is refused after the chain's reservation (the image is missing) releases the
    /// reservation: the next resume starts a run; it neither attaches nor is refused.
    /// `chainStarts` is private to the coordinator, so the release is seen through that resume.
    @Test func aRefusedStartReleasesTheChainReservation() async throws {
        let w = R.world()
        let a = try await R.firstRun(w, files: [".claude/projects/-work/\(R.session).jsonl"])
        let before = w.records.runs.count
        w.images.decide(.fail("No base image is built."))
        await #expect(throws: AviaryError.self) {
            _ = try await w.coordinator.start(R.resuming(w, a.rawValue))
        }
        #expect(w.records.runs.count == before)
        w.images.decide(.boot(FakeImages.image, warning: nil))
        let answer = try await w.coordinator.start(R.resuming(w, a.rawValue))
        #expect(!answer.liveRun)
        #expect(w.records.runs.count == before + 1)
        w.agentExits()
        _ = await w.coordinator.end(of: answer.runId)
    }
}
