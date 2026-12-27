import AviaryKit
import AviaryWorkspace
import Foundation
import Testing

@testable import AviaryRuns

/// A resume continues only a saved state that holds a conversation.
/// Otherwise the agent starts a new one, with a note. For a state the daemon cannot look into,
/// an agent that ends with code 1 at once after a continue is started fresh by the next resume,
/// once.
@Suite struct RunResumeFreshTests {
    typealias R = RunResumeTests

    /// An agent whose kept folder is not the one of its session layout.
    static func uncheckedWorld() -> World {
        World(persist: ["~/.agent"], resumeArgs: R.resume, continueArgs: ["--continue"])
    }

    static func end(_ w: World, _ id: RunID, code: Int = 0) async {
        w.agentExits(code: code)
        _ = await w.coordinator.end(of: id)
    }

    @Test func aSavedStateWithoutAConversationStartsTheAgentFresh() async throws {
        let w = R.world()
        let first = try await R.firstRun(w, files: [".claude/notes", ".claude/todos/a.json"])
        let started = try await w.coordinator.start(R.resuming(w, first.rawValue))
        #expect(try R.argv(w, started.runId) == ["claude", "--user"])
        #expect(started.warnings.contains(RunCoordinator.freshResumeNote))
        #expect(
            await w.coordinator.notes(for: started.runId).contains(RunCoordinator.freshResumeNote))
        #expect(w.records.run(started.runId)?.resumeOf == first.rawValue)
        await Self.end(w, started.runId)
    }

    /// An empty session file is no conversation either.
    @Test func anEmptySessionFileIsNoConversation() async throws {
        let w = R.world()
        w.vms.script.withLock {
            $0.collectFrames = [
                .file(path: ".claude/projects/-work/\(R.session).jsonl", mode: 0o600, size: 0),
                .end(files: 1, bytes: 0, skipped: 0),
            ]
        }
        let started = try await w.startRunning()
        await Self.end(w, started.runId)
        let again = try await w.coordinator.start(R.resuming(w, started.runId.rawValue))
        #expect(try R.argv(w, again.runId) == ["claude", "--user"])
        await Self.end(w, again.runId)
    }

    @Test func aSavedConversationStillContinuesWithoutTheNote() async throws {
        let w = R.world()
        let first = try await R.firstRun(w, files: R.unnamed + [".claude/notes"])
        #expect(w.records.run(first)?.agentSessionId == nil)
        let started = try await w.coordinator.start(R.resuming(w, first.rawValue))
        #expect(try R.argv(w, started.runId) == ["claude", "--continue", "--user"])
        #expect(!started.warnings.contains(RunCoordinator.freshResumeNote))
        await Self.end(w, started.runId)
    }

    /// The task folder is the conversation's: a resume of a resume writes beside the first
    /// run's prompt file, under its own name.
    @Test func aResumedRunWritesItsPromptIntoTheFirstRunsTaskFolder() async throws {
        let w = World(
            persist: R.persist, resumeArgs: R.resume, continueArgs: ["--continue"],
            promptArgs: ["--", "{prompt}"])
        let first = try await R.firstRun(w, files: [".claude/projects/-work/\(R.session).jsonl"])
        var request = R.resuming(w, first.rawValue)
        request.prompt = try RunPrompt.parse(String(repeating: "a", count: 2000))
        let second = try await w.coordinator.start(request)
        _ = try R.argv(w, second.runId)
        let vm = try #require(w.onlyRunVM(second.runId))
        let channels = try #require(w.vms.channels(vm))
        guard case .configureRun(let configure)? = channels.sent.first else {
            Issue.record("no configureRun")
            return
        }
        let path = ".aviary/task/\(first.rawValue)/prompt-\(second.runId.rawValue).md"
        #expect(configure.homeFiles.map(\.path).contains(path))
        await Self.end(w, second.runId)
    }

    @Test func aStoredSessionStillResumesWithItsId() async throws {
        let w = R.world()
        let first = try await R.firstRun(w, files: [".claude/projects/-work/\(R.session).jsonl"])
        let started = try await w.coordinator.start(R.resuming(w, first.rawValue))
        #expect(try R.argv(w, started.runId) == ["claude", "--resume", R.session, "--user"])
        #expect(!started.warnings.contains(RunCoordinator.freshResumeNote))
        await Self.end(w, started.runId)
    }

    @Test func theLayoutFolderDecidesWhetherTheStateCanBeLookedInto() {
        func launch(_ persist: [String], _ sessions: AgentSessionPattern?) -> RunAgentLaunch {
            RunAgentLaunch(displayName: "a", argv: ["a"], persist: persist, sessions: sessions)
        }
        #expect(RunCoordinator.keptSessions(launch(["~/.claude/projects"], .claudeProjects)) != nil)
        #expect(RunCoordinator.keptSessions(launch(["~/.claude"], .claudeProjects)) != nil)
        #expect(RunCoordinator.keptSessions(launch(["~/.codex/sessions"], .codexRollouts)) != nil)
        #expect(
            RunCoordinator.keptSessions(launch(["~/.claude/projects/x"], .claudeProjects)) == nil)
        #expect(RunCoordinator.keptSessions(launch(["~/.claude/proj"], .claudeProjects)) == nil)
        #expect(RunCoordinator.keptSessions(launch(["~/.claude/projects"], .codexRollouts)) == nil)
        #expect(RunCoordinator.keptSessions(launch(["~/"], .claudeProjects)) == nil)
        #expect(RunCoordinator.keptSessions(launch([], .claudeProjects)) == nil)
        // A definition that does not say where its sessions are.
        #expect(RunCoordinator.keptSessions(launch(["~/.claude"], nil)) == nil)
    }

    /// The fallback: the first resume continues; its agent ends with code 1 at once, so the
    /// next resume starts it fresh with the note. That fresh run is never marked, so a quick
    /// code 1 of it does not start the agent fresh a second time.
    @Test func aContinueThatEndsAtOnceIsStartedFreshOnceAndNeverTwice() async throws {
        let w = Self.uncheckedWorld()
        let first = try await R.firstRun(w, files: [".agent/state"])
        w.vms.script.withLock { $0.collectFrames = R.frames([".agent/state"]) }
        let second = try await w.coordinator.start(R.resuming(w, first.rawValue))
        #expect(try R.argv(w, second.runId) == ["claude", "--continue", "--user"])
        await Self.end(w, second.runId, code: 1)

        let third = try await w.coordinator.start(R.resuming(w, second.runId.rawValue))
        #expect(try R.argv(w, third.runId) == ["claude", "--user"])
        #expect(third.warnings.contains(RunCoordinator.freshResumeNote))
        await Self.end(w, third.runId, code: 1)

        let fourth = try await w.coordinator.start(R.resuming(w, third.runId.rawValue))
        #expect(try R.argv(w, fourth.runId) == ["claude", "--continue", "--user"])
        #expect(!fourth.warnings.contains(RunCoordinator.freshResumeNote))
        await Self.end(w, fourth.runId)
    }

    /// A continue whose agent ends well, or with another code, is not a failed continue.
    @Test func aContinueThatEndsOtherwiseStillContinues() async throws {
        for code in [0, 2] {
            let w = Self.uncheckedWorld()
            let first = try await R.firstRun(w, files: [".agent/state"])
            w.vms.script.withLock { $0.collectFrames = R.frames([".agent/state"]) }
            let second = try await w.coordinator.start(R.resuming(w, first.rawValue))
            await Self.end(w, second.runId, code: code)
            let third = try await w.coordinator.start(R.resuming(w, second.runId.rawValue))
            #expect(
                try R.argv(w, third.runId) == ["claude", "--continue", "--user"], "code \(code)")
            await Self.end(w, third.runId)
        }
    }
}
