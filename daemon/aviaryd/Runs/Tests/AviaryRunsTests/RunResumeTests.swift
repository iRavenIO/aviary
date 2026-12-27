import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Resume of an ended run. The session name comes from a file the agent wrote in
/// the VM, and `resumeOf` comes from the client; both are checked before anything is started.
@Suite struct RunResumeTests {
    static let persist = ["~/.claude"]
    static let session = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
    static let resume = ["--resume", "{session}"]
    /// A saved conversation whose session the finder cannot name: two changed session files
    /// with no time in their last line.
    static let unnamed = [
        ".claude/projects/-work/\(session).jsonl",
        ".claude/projects/-work/1a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d.jsonl",
    ]

    static func frames(_ paths: [String]) -> [BulkFrame] {
        var out: [BulkFrame] = []
        for path in paths {
            out.append(.file(path: path, mode: 0o600, size: 1))
            out.append(.data([0x61]))
        }
        out.append(.end(files: paths.count, bytes: paths.count, skipped: 0))
        return out
    }

    static func world(continueArgs: [String]? = ["--continue"], resumeArgs: [String]? = resume)
        -> World
    {
        World(persist: persist, resumeArgs: resumeArgs, continueArgs: continueArgs)
    }

    /// A run that saves the given files and ends.
    static func firstRun(_ w: World, files: [String]) async throws -> RunID {
        w.vms.script.withLock { $0.collectFrames = frames(files) }
        let started = try await w.startRunning()
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        return started.runId
    }

    /// A run whose end was not stored never answers a resume as the live one.
    @Test func aResumeWritesAHeldEndFirst() async throws {
        let w = Self.world()
        w.records.failEnds.withLock { $0 = .max }
        let first = try await Self.firstRun(
            w, files: [".claude/projects/-work/\(Self.session).jsonl"])
        #expect(w.records.run(first)?.state == .running)
        await Self.expectRefused(w, first.rawValue, .internal)
        #expect(w.records.run(first)?.state == .running)
        w.records.failEnds.withLock { $0 = 0 }
        w.vms.script.withLock { $0.collectFrames = Self.frames([]) }
        let next = try await w.coordinator.start(Self.resuming(w, first.rawValue))
        #expect(next.runId != first && !next.liveRun)
        #expect(w.records.run(first)?.state == .completed)
        #expect(w.records.run(next.runId)?.resumeOf == first.rawValue)
        w.agentExits()
        _ = await w.coordinator.end(of: next.runId)
    }

    static func resuming(_ w: World, _ id: String?) -> StartRunRequest {
        var request = w.request(arguments: ["--user"])
        request.resumeOf = id
        return request
    }

    static func argv(_ w: World, _ runId: RunID) throws -> [String] {
        let vm = try #require(w.onlyRunVM(runId))
        let channels = try #require(w.vms.channels(vm))
        guard case .configureRun(let configure)? = channels.sent.first else {
            Issue.record("no configureRun")
            return []
        }
        return configure.argv
    }

    static func expectRefused(
        _ w: World, _ id: String?, _ code: AviaryError.Code,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let before = w.records.runs.count
        do {
            _ = try await w.coordinator.start(resuming(w, id))
            Issue.record("the start was not refused", sourceLocation: sourceLocation)
        } catch {
            #expect(error.code == code, "\(error.message)", sourceLocation: sourceLocation)
        }
        // A refusal comes before a run exists.
        #expect(w.records.runs.count == before, sourceLocation: sourceLocation)
    }

    @Test func aSavedSessionIsStoredAndResumedWithItsIdAndTheArgumentOrder() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(
            w, files: [".claude/projects/-work/\(Self.session).jsonl"])
        #expect(w.records.run(first)?.agentSessionId == Self.session)
        w.records.seed(
            {
                var run = w.records.run(first)!
                run.title = "Fix the build"
                run.pinned = true
                return run
            }())
        w.config.set(FrozenRunConfig(skipPermissions: true, configHash: "h"))
        w.vms.script.withLock { $0.collectFrames = Self.frames([]) }
        let started = try await w.coordinator.start(Self.resuming(w, first.rawValue))
        // Launch argv, then the agent's skip arguments, then the resume arguments, then the
        // person's own arguments last.
        #expect(
            try Self.argv(w, started.runId)
                == ["claude", "--dangerously-skip-permissions", "--resume", Self.session, "--user"]
        )
        let row = try #require(w.records.run(started.runId))
        #expect(row.resumeOf == first.rawValue)
        #expect(row.title == "Fix the build")
        #expect(row.pinned)
        #expect(row.projectId == w.records.run(first)?.projectId)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func withoutAStoredSessionTheContinueArgumentsAreUsed() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: Self.unnamed)
        #expect(w.records.run(first)?.agentSessionId == nil)
        let started = try await w.coordinator.start(Self.resuming(w, first.rawValue))
        #expect(try Self.argv(w, started.runId) == ["claude", "--continue", "--user"])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// Security negative test: `--continue` opens the newest conversation of the
    /// stored state. When a later run of the project and agent may have saved its own, resuming
    /// an older run without a stored session is refused, not sent to the other conversation.
    @Test func continueIsRefusedWhenALaterRunMayHaveSavedState() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: Self.unnamed)
        let later = try await Self.firstRun(w, files: Self.unnamed)
        await Self.expectRefused(w, first.rawValue, .invalidState)
        // The newest run still resumes with continue.
        let started = try await w.coordinator.start(Self.resuming(w, later.rawValue))
        #expect(try Self.argv(w, started.runId) == ["claude", "--continue", "--user"])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// A resumed run in which the agent changed no session file keeps the session
    /// of the run it resumed, so a resume of it continues the same conversation.
    @Test func aResumedRunKeepsTheSessionOfItsSource() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(
            w, files: [".claude/projects/-work/\(Self.session).jsonl"])
        // The conversation stays in the saved state, unchanged.
        w.vms.script.withLock {
            $0.collectFrames = Self.frames([
                ".claude/projects/-work/\(Self.session).jsonl", ".claude/notes",
            ])
        }
        let second = try await w.coordinator.start(Self.resuming(w, first.rawValue))
        #expect(w.records.run(second.runId)?.agentSessionId == Self.session)
        w.agentExits()
        _ = await w.coordinator.end(of: second.runId)
        #expect(w.records.run(second.runId)?.agentSessionId == Self.session)
        let third = try await w.coordinator.start(Self.resuming(w, second.runId.rawValue))
        #expect(try Self.argv(w, third.runId) == ["claude", "--resume", Self.session, "--user"])
        w.agentExits()
        _ = await w.coordinator.end(of: third.runId)
    }

    /// With no saved state for the project and agent, a resume is refused before
    /// any VM starts.
    @Test func aResumeWithoutASavedStateIsRefused() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(
            w, files: [".claude/projects/-work/\(Self.session).jsonl"])
        let store = try #require(w.workspaces.agentStates)
        let projectId = try #require(w.records.run(first)?.projectId)
        let file = URL(fileURLWithPath: store.storageRoot)
            .appendingPathComponent("projects/\(projectId)/agent-state/claude-code/state.bin")
        #expect(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: file)
        await Self.expectRefused(w, first.rawValue, .invalidState)
    }

    /// A stored id that is not a canonical UUID is not copied to the resumed run.
    @Test func aBadStoredIdIsNotCopied() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: [".claude/notes"])
        var tampered = try #require(w.records.run(first))
        tampered.agentSessionId = "x; touch /tmp/owned"
        w.records.seed(tampered)
        let started = try await w.coordinator.start(Self.resuming(w, first.rawValue))
        #expect(w.records.run(started.runId)?.agentSessionId == nil)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func withoutASessionAndWithoutContinueArgumentsItIsRefused() async throws {
        let w = Self.world(continueArgs: nil)
        let first = try await Self.firstRun(w, files: Self.unnamed)
        await Self.expectRefused(w, first.rawValue, .invalidState)
    }

    @Test func anAgentWithoutResumeArgumentsUsesContinueEvenWithAStoredSession() async throws {
        let w = Self.world(resumeArgs: nil)
        let first = try await Self.firstRun(
            w, files: [".claude/projects/-work/\(Self.session).jsonl"])
        let started = try await w.coordinator.start(Self.resuming(w, first.rawValue))
        #expect(try Self.argv(w, started.runId) == ["claude", "--continue", "--user"])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    // MARK: Names from the guest

    /// Every name here passes the state store's own path check, so the finder is
    /// what refuses it.
    @Test func badSessionNamesFromTheGuestAreIgnored() async throws {
        let bad = [
            ".claude/projects/-work/\(Self.session.uppercased()).jsonl",
            ".claude/projects/-work/\(Self.session)0.jsonl",
            ".claude/projects/-work/x/\(Self.session).jsonl",
            ".claude/projects/\(Self.session).jsonl",
            ".claude/other/-work/\(Self.session).jsonl",
            ".claude/projects/-work/\(Self.session)extra.jsonl",
            ".claude/projects/-work/\(Self.session).jsonl.bak",
            ".claude/projects/-work/" + String(repeating: "a", count: 200) + ".jsonl",
        ]
        for path in bad {
            let w = Self.world()
            let first = try await Self.firstRun(w, files: [path])
            #expect(w.records.run(first)?.agentSessionId == nil, "path \(path.prefix(60))")
            // None of them is a conversation, so the agent starts fresh, and no guest text
            // reaches the arguments.
            let started = try await w.coordinator.start(Self.resuming(w, first.rawValue))
            #expect(try Self.argv(w, started.runId) == ["claude", "--user"])
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        }
    }

    @Test func aStoredIdThatIsNotACanonicalUUIDIsNeverPassedOn() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: Self.unnamed)
        // A row that was edited on disk: the check is made again before the substitution.
        var tampered = try #require(w.records.run(first))
        tampered.agentSessionId = "x; touch /tmp/owned"
        w.records.seed(tampered)
        let started = try await w.coordinator.start(Self.resuming(w, first.rawValue))
        #expect(try Self.argv(w, started.runId) == ["claude", "--continue", "--user"])
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    // MARK: resumeOf from the client

    @Test func aTextThatIsNotARunIdIsRefused() async {
        let w = Self.world()
        for text in ["", "../etc/passwd", "run_", "run_nothing", "x; rm -rf /", "\(Self.session)"] {
            await Self.expectRefused(w, text, .notFound)
        }
    }

    @Test func aRunThatDoesNotExistIsRefused() async {
        let w = Self.world()
        await Self.expectRefused(w, RunID(generator: ULIDGenerator()).rawValue, .notFound)
    }

    @Test func aRunOfAnotherProjectOrAgentIsRefused() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: [".claude/notes"])
        var otherProject = try #require(w.records.run(first))
        otherProject.id = RunID(generator: ULIDGenerator())
        otherProject.projectId = "proj-other1"
        w.records.seed(otherProject)
        await Self.expectRefused(w, otherProject.id.rawValue, .conflict)
        var otherAgent = otherProject
        otherAgent.id = RunID(generator: ULIDGenerator())
        otherAgent.projectId = try #require(w.records.run(first)?.projectId)
        otherAgent.agentId = "other-agent"
        w.records.seed(otherAgent)
        await Self.expectRefused(w, otherAgent.id.rawValue, .conflict)
    }

    /// A resume of a live run starts nothing and answers
    /// with that run's id.
    @Test func aRunThatIsStillLiveIsAnsweredWithItsId() async throws {
        let w = Self.world()
        w.vms.script.withLock { $0.collectFrames = Self.frames([".claude/notes"]) }
        let live = try await w.startRunning()
        let before = w.records.runs.count
        let answer = try await w.coordinator.start(Self.resuming(w, live.runId.rawValue))
        #expect(answer.liveRun && answer.runId == live.runId && answer.terminal == nil)
        #expect(w.records.runs.count == before)
        w.agentExits()
        _ = await w.coordinator.end(of: live.runId)
    }

    @Test func aRowThatSaysLiveWithNoSessionInTheCoordinatorIsAnsweredToo() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: [".claude/notes"])
        for state in [RunState.queued, .starting, .running, .paused] {
            var row = try #require(w.records.run(first))
            row.id = RunID(generator: ULIDGenerator())
            row.state = state
            w.records.seed(row)
            let before = w.records.runs.count
            let answer = try await w.coordinator.start(Self.resuming(w, row.id.rawValue))
            #expect(answer.liveRun && answer.runId == row.id)
            #expect(w.records.runs.count == before)
        }
    }

    @Test func aRunWithUndecidedChangesIsRefused() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: [".claude/notes"])
        for status in [RunChangeStatus.pending, .partial] {
            var row = try #require(w.records.run(first))
            row.id = RunID(generator: ULIDGenerator())
            row.changeStatus = status
            w.records.seed(row)
            await Self.expectRefused(w, row.id.rawValue, .invalidState)
        }
    }

    @Test func aRunThatKeepsNoAgentStateIsRefused() async throws {
        let w = Self.world()
        let first = try await Self.firstRun(w, files: [".claude/notes"])
        var request = Self.resuming(w, first.rawValue)
        request.noSavedState = true
        let before = w.records.runs.count
        do {
            _ = try await w.coordinator.start(request)
            Issue.record("the start was not refused")
        } catch {
            #expect(error.code == .invalidState)
        }
        #expect(w.records.runs.count == before)

        // An agent with no `persist` entries has no state to resume from either.
        let plain = World(resumeArgs: Self.resume, continueArgs: ["--continue"])
        for row in w.records.runs { plain.records.seed(row) }
        await Self.expectRefused(plain, first.rawValue, .invalidState)
    }

    @Test func aRequestWithoutResumeOfStartsAFreshRunAsBefore() async throws {
        let w = Self.world()
        _ = try await Self.firstRun(w, files: [".claude/projects/-work/\(Self.session).jsonl"])
        let started = try await w.startRunning()
        #expect(try Self.argv(w, started.runId) == ["claude", "--version"])
        #expect(w.records.run(started.runId)?.resumeOf == nil)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    @Test func resumeOfIsOptionalInTheRequestCoding() throws {
        let old =
            #"{"agentId":"a","projectRoot":"/p","workingFolder":"/p","columns":80,"rows":24,"term":"x","environment":{},"arguments":[],"stdin":"tty","stdout":"tty","stderr":"tty"}"#
        let decoded = try JSONDecoder().decode(StartRunRequest.self, from: Data(old.utf8))
        #expect(decoded.resumeOf == nil)
        var request = decoded
        request.resumeOf = "run_x"
        let again = try JSONDecoder().decode(
            StartRunRequest.self, from: JSONEncoder().encode(request))
        #expect(again.resumeOf == "run_x")
    }
}
