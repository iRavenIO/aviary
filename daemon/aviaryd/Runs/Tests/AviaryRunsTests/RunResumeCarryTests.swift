import AviaryKit
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The carrier of the tests: records each call, carries what it was given.
final class FakeCarrier: RunChangeCarrying, Sendable {
    let carries = Mutex<[(RunID, RunID)]>([])
    let released = Mutex<[RunID]>([])
    let settled = Mutex<[RunID]>([])
    let built = Mutex<[RunID]>([])
    let failCarry = Mutex<AviaryError?>(nil)
    let answer = Mutex<WorkspaceCarry?>(nil)
    let settleNotes = Mutex<[String]>([])
    let problem = Mutex<String?>(nil)

    func carry(source: RunID, into run: RunID) async throws(AviaryError) -> WorkspaceCarry {
        if let error = failCarry.withLock({ $0 }) { throw error }
        carries.withLock { $0.append((source, run)) }
        return answer.withLock { $0 } ?? WorkspaceCarry(source: source)
    }

    func releaseCarry(into run: RunID) async { released.withLock { $0.append(run) } }

    func carryBuilt(into run: RunID) async { built.withLock { $0.append(run) } }

    func settleCarry(run: RunID) async -> [String] {
        settled.withLock { $0.append(run) }
        return settleNotes.withLock { $0 }
    }

    func carryProblem(source: RunID) async -> String? { problem.withLock { $0 } }
}

/// Migration 11: a run whose Changes are not decided is resumed from its own files, and its
/// change set is carried into the new run.
@Suite(.timeLimit(.minutes(1))) struct RunResumeCarryTests {
    typealias R = RunResumeTests

    static func world(_ carrier: FakeCarrier) -> World {
        World(
            persist: R.persist, resumeArgs: R.resume, continueArgs: ["--continue"],
            carrier: carrier)
    }

    /// An ended run of `w` with the given change status.
    static func source(_ w: World, _ status: RunChangeStatus) async throws -> Run {
        let first = try await R.firstRun(w, files: [".claude/notes"])
        var row = try #require(w.records.run(first))
        row.changeStatus = status
        w.records.seed(row)
        return row
    }

    @Test func undecidedChangesAreResumedFromTheSourceAndCarried() async throws {
        for status in [RunChangeStatus.pending, .partial] {
            let carrier = FakeCarrier()
            let w = Self.world(carrier)
            let source = try await Self.source(w, status)
            carrier.answer.withLock {
                $0 = WorkspaceCarry(
                    source: source.id, baseFromHead: ["a.txt"], workFromBase: ["b.txt"])
            }
            // The Play button: no refusal for the run any more.
            #expect(await w.coordinator.resumeRefusals([source]).isEmpty)
            w.vms.script.withLock { $0.collectFrames = R.frames([]) }
            let started = try await w.coordinator.start(R.resuming(w, source.id.rawValue))
            #expect(carrier.carries.withLock { $0.map(\.0) } == [source.id])
            #expect(carrier.carries.withLock { $0.map(\.1) } == [started.runId])
            // The workspace was built from the source, with what the carrier said.
            #expect(
                w.workspaces.carriedBuilds.withLock { $0 }
                    == [
                        WorkspaceCarry(
                            source: source.id, baseFromHead: ["a.txt"], workFromBase: ["b.txt"])
                    ])
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
            #expect(carrier.settled.withLock { $0 } == [started.runId])
            // The source is protected until the build is done, then let go.
            #expect(carrier.built.withLock { $0 } == [started.runId])
            #expect(carrier.released.withLock { $0 }.isEmpty)
        }
    }

    /// A resume by hand never opens a network that the run had closed.
    @Test(arguments: [
        // (the run's last mode, the files' mode, chosen after the end, asked now, expected)
        (NetworkMode.allowlist, NetworkMode.open, false, NetworkMode?.none, NetworkMode.allowlist),
        (.blocked, .open, false, nil, .blocked),
        (.open, .allowlist, false, nil, .allowlist),
        (.agentMcp, .open, false, nil, .agentMcp),
        (.allowlist, .open, true, nil, .open),
        (.allowlist, .open, false, .open, .open),
    ])
    func aResumeKeepsTheStricterNetwork(
        last: NetworkMode, files: NetworkMode, chosen: Bool, asked: NetworkMode?,
        expected: NetworkMode
    ) async throws {
        let w = Self.world(FakeCarrier())
        var row = try await Self.source(w, .applied)
        row.networkMode = last
        if chosen { row.stats = .object([KeptRunLimits.networkMember: .string(files.rawValue)]) }
        w.records.seed(row)
        w.config.set(FrozenRunConfig(networkMode: files, configHash: "hash-1"))
        w.vms.script.withLock { $0.collectFrames = R.frames([]) }
        var request = R.resuming(w, row.id.rawValue)
        request.networkMode = asked
        let started = try await w.coordinator.start(request)
        #expect(w.records.run(started.runId)?.networkMode == expected)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func aDecidedRunIsBuiltFromTheProjectAsBefore() async throws {
        let carrier = FakeCarrier()
        let w = Self.world(carrier)
        let source = try await Self.source(w, .applied)
        w.vms.script.withLock { $0.collectFrames = R.frames([]) }
        let started = try await w.coordinator.start(R.resuming(w, source.id.rawValue))
        #expect(carrier.carries.withLock { $0 }.isEmpty)
        #expect(w.workspaces.carriedBuilds.withLock { $0 }.isEmpty)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(carrier.settled.withLock { $0 }.isEmpty)
    }

    @Test func aCarriedRunIsRefusedInTheListAndAtTheStart() async throws {
        let w = Self.world(FakeCarrier())
        let source = try await Self.source(w, .carried)
        let message = try #require(await w.coordinator.resumeRefusals([source])[source.id])
        #expect(
            message
                == "The run \(source.id.rawValue) cannot be resumed: its changes were carried "
                + "into a later run. Resume that run instead.")
        #expect(await RunResumeRefusalTests.startRefusal(w, source.id) == message)
    }

    @Test func missingSavedCopiesAreRefusedBeforeARunExists() async throws {
        let carrier = FakeCarrier()
        let w = Self.world(carrier)
        let source = try await Self.source(w, .pending)
        w.workspaces.carryProblemText.withLock { $0 = "its saved copies are gone" }
        let message = try #require(await w.coordinator.resumeRefusals([source])[source.id])
        #expect(message.hasSuffix("cannot be resumed: its saved copies are gone."))
        await R.expectRefused(w, source.id.rawValue, .invalidState)
        #expect(carrier.carries.withLock { $0 }.isEmpty)
    }

    @Test func aFailedCarriedBuildGivesTheChangesBack() async throws {
        let carrier = FakeCarrier()
        let w = Self.world(carrier)
        let source = try await Self.source(w, .pending)
        w.workspaces.failCarriedBuild.withLock {
            $0 = AviaryError(.shareRefused, message: "The project folder was replaced.")
        }
        do {
            let started = try await w.coordinator.start(R.resuming(w, source.id.rawValue))
            // A start that should have failed must not leave the test waiting for its end.
            Issue.record("the start was not refused")
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        } catch {}
        let new = try #require(w.records.runs.first { $0.resumeOf == source.id.rawValue })
        #expect(carrier.released.withLock { $0 } == [new.id])
        #expect(carrier.built.withLock { $0 }.isEmpty)
        #expect(w.records.run(new.id)?.state == .failed)
    }

    @Test func aRefusedCarryBuildsNothing() async throws {
        let carrier = FakeCarrier()
        let w = Self.world(carrier)
        let source = try await Self.source(w, .pending)
        carrier.failCarry.withLock {
            $0 = AviaryError(.invalidState, message: "no longer undecided")
        }
        do {
            let started = try await w.coordinator.start(R.resuming(w, source.id.rawValue))
            // A start that should have failed must not leave the test waiting for its end.
            Issue.record("the start was not refused")
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        } catch {}
        #expect(w.workspaces.carriedBuilds.withLock { $0 }.isEmpty)
        #expect(carrier.released.withLock { $0 }.isEmpty)
    }

    /// (c): a restart settles the carry of a run that was Starting.
    static func startingResume(_ w: World) -> Run {
        let run = Run(
            id: RunID(generator: ULIDGenerator()), projectId: "proj-abc123",
            agentId: "claude-code", vmId: nil, state: .starting, cwd: World.projectPath,
            profile: "strict", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist, resumeOf: "01SOURCE")
        w.records.seed(run)
        return run
    }

    @Test func aStartingRunThatCarriedIsSettledAtRecovery() async throws {
        let carrier = FakeCarrier()
        let w = Self.world(carrier)
        let run = Self.startingResume(w)
        _ = try await w.coordinator.recover()
        #expect(carrier.settled.withLock { $0 } == [run.id])
        #expect(w.records.run(run.id)?.state == .interrupted)
    }

    @Test func recoveryLogsWhatTheCarrierSays() async throws {
        let carrier = FakeCarrier()
        carrier.settleNotes.withLock { $0 = ["its changes were given back"] }
        let w = Self.world(carrier)
        let run = Self.startingResume(w)
        _ = try await w.coordinator.recover()
        #expect(
            w.daemonLogLines.contains {
                $0 == "Run \(run.id.rawValue): its changes were given back"
            })
    }

    /// A name that is not text refuses the resume before a run exists.
    @Test func aNameThatIsNotTextRefusesTheResumeBeforeARunExists() async throws {
        let carrier = FakeCarrier()
        let w = Self.world(carrier)
        let source = try await Self.source(w, .pending)
        carrier.problem.withLock { $0 = "a name is not valid text" }
        let message = try #require(await w.coordinator.resumeRefusals([source])[source.id])
        #expect(message.hasSuffix("cannot be resumed: a name is not valid text."))
        await R.expectRefused(w, source.id.rawValue, .invalidState)
        #expect(carrier.carries.withLock { $0 }.isEmpty)
        #expect(!w.records.runs.contains { $0.resumeOf == source.id.rawValue })
    }

    @Test func textNamesAreNotRefusedAtTheResume() async throws {
        let carrier = FakeCarrier()
        let w = Self.world(carrier)
        let source = try await Self.source(w, .pending)
        #expect(await w.coordinator.resumeRefusals([source]).isEmpty)
    }
}
