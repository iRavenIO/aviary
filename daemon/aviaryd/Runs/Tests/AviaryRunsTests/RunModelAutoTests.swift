import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// A picker that answers a fixed model and keeps what it was asked and told.
final class FakeModelPick: RunModelPicking, Sendable {
    let answer: Mutex<String?>
    /// The prompts the picks got, in order (nil when none was passed).
    let prompts = Mutex<[String?]>([])
    let models = Mutex<[[String]]>([])
    /// Whether each pick could ask the on-device model.
    let asks = Mutex<[Bool]>([])
    let applied = Mutex<[(RunModelPick, RunID)]>([])
    /// The reason of each answer.
    let reason = Mutex<ModelPickReason>(.chosenFromPrompt)

    init(answer: String?) { self.answer = Mutex(answer) }

    func pick(
        projectId: String, agentId: String, models list: [String], prompt: RunPrompt?,
        askModel: Bool
    )
        async -> RunModelPick?
    {
        prompts.withLock { $0.append(prompt?.text) }
        asks.withLock { $0.append(askModel) }
        models.withLock { $0.append(list) }
        let why = reason.withLock { $0 }
        return answer.withLock { $0 }.map { RunModelPick(model: $0, reason: why) }
    }

    func recordApplied(_ pick: RunModelPick, run: RunID) async {
        applied.withLock { $0.append((pick, run)) }
    }
}

/// Amendment C69: model Auto is resolved once at start, the task text reaches the agent only as
/// the definition's `promptArgs` say, and the text never shows in a record, a log or an error.
@Suite struct RunModelAutoTests {
    static let options = RunAgentModelTests.options
    static let promptArgs = ["--", "{prompt}"]
    static let marker = "SECRET-TASK-TEXT-7f3a"

    static func auto(provider: String = "local-model") -> FrozenRunConfig {
        var config = FrozenRunConfig(configHash: "h", agentModel: "auto")
        config.effectiveConfig = .object([
            "auto": .object(["model": .string("suggest"), "provider": .string(provider)])
        ])
        return config
    }

    static func world(_ pick: FakeModelPick?, modelOptions: AgentModelOptions = options) -> World {
        World(
            persist: ["~/.claude"], resumeArgs: ["--resume", "{session}"],
            continueArgs: ["--continue"], modelOptions: modelOptions, promptArgs: promptArgs,
            modelPick: pick)
    }

    static func request(_ w: World, prompt: String?) -> StartRunRequest {
        var request = w.request(arguments: [])
        request.prompt = prompt.flatMap(RunPrompt.init)
        return request
    }

    @Test func thePickIsPassedAndRecordedOnce() async throws {
        let pick = FakeModelPick(answer: "sonnet")
        let w = Self.world(pick)
        w.config.set(Self.auto())
        let started = try await w.coordinator.start(Self.request(w, prompt: "fix it"))
        #expect(try RunAgentModelTests.argv(w) == ["claude", "--model", "sonnet", "--", "fix it"])
        #expect(pick.prompts.withLock { $0 } == ["fix it"])
        #expect(pick.models.withLock { $0 } == [["opus", "sonnet"]])
        let applied = pick.applied.withLock { $0 }
        #expect(applied.count == 1 && applied.first?.0.model == "sonnet")
        #expect(applied.first?.1 == started.runId)
        #expect(applied.first?.0.step.domain == .model)
        #expect(applied.first?.0.step.result == .applied)
        #expect(ModelAuto.recordedModel(of: try #require(w.onlyRun)) == "sonnet")
        w.agentExits()
    }

    /// Amendment C78: with the rules provider the pick reads the task text for the design
    /// words, in this process, and may not ask the on-device model.
    @Test func withTheRulesProviderThePickMayNotAskTheModel() async throws {
        let pick = FakeModelPick(answer: "opus")
        let w = Self.world(pick)
        w.config.set(Self.auto(provider: "rules"))
        _ = try await w.coordinator.start(Self.request(w, prompt: "fix it"))
        #expect(pick.prompts.withLock { $0 } == ["fix it"])
        #expect(pick.asks.withLock { $0 } == [false])
        w.agentExits()
    }

    /// Security negative test: a pick outside the definition's list is never passed; the run
    /// falls back to the first listed model.
    @Test func aPickOutsideTheListFallsBackToTheFirstModel() async throws {
        for answer in ["haiku", "-x", "--dangerously-skip-permissions", nil] as [String?] {
            let pick = FakeModelPick(answer: answer)
            let w = Self.world(pick)
            w.config.set(Self.auto())
            _ = try await w.coordinator.start(Self.request(w, prompt: nil))
            #expect(try RunAgentModelTests.argv(w) == ["claude", "--model", "opus"])
            #expect(pick.applied.withLock { $0.first?.0.reason } == .firstListed)
            w.agentExits()
        }
    }

    @Test func withNoPickerTheFirstModelIsUsed() async throws {
        let w = Self.world(nil)
        w.config.set(Self.auto())
        _ = try await w.coordinator.start(Self.request(w, prompt: nil))
        #expect(try RunAgentModelTests.argv(w) == ["claude", "--model", "opus"])
        w.agentExits()
    }

    /// Security negative test: Auto for an agent whose definition lists no models is refused
    /// before a run exists.
    @Test func autoForAnAgentWithNoModelsIsRefused() async throws {
        let w = Self.world(FakeModelPick(answer: "opus"), modelOptions: .none)
        w.config.set(Self.auto())
        await #expect(throws: AviaryError.self) {
            _ = try await w.coordinator.start(Self.request(w, prompt: nil))
        }
        #expect(w.records.runs.isEmpty)
    }

    @Test func aResumedRunKeepsItsEarlierModel() async throws {
        let pick = FakeModelPick(answer: "sonnet")
        let w = Self.world(pick)
        w.config.set(Self.auto())
        let first = try await RunResumeTests.firstRun(w, files: [".claude/notes"])
        #expect(ModelAuto.recordedModel(of: try #require(w.records.run(first))) == "sonnet")
        // The picker would now answer another model; a resume does not ask it.
        pick.answer.withLock { $0 = "opus" }
        var request = Self.request(w, prompt: nil)
        request.resumeOf = first.rawValue
        let started = try await w.coordinator.start(request)
        #expect(try RunResumeTests.argv(w, started.runId).contains("sonnet"))
        #expect(try !RunResumeTests.argv(w, started.runId).contains("opus"))
        #expect(ModelAuto.recordedModel(of: try #require(w.records.run(started.runId))) == "sonnet")
        #expect(pick.prompts.withLock { $0.count } == 1)
        #expect(pick.applied.withLock { $0.last?.0.reason } == .keptFromResumedRun)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// Amendment C81: a resume whose new task asks for design steps up; any other answer of the
    /// picker keeps the earlier model.
    @Test func aResumeWithADesignTaskStepsUp() async throws {
        for (reason, expected) in [
            (ModelPickReason.designTask, "opus"), (ModelPickReason.chosenFromPrompt, "sonnet"),
        ] {
            let pick = FakeModelPick(answer: "sonnet")
            let w = Self.world(pick)
            w.config.set(Self.auto())
            let first = try await RunResumeTests.firstRun(w, files: [".claude/notes"])
            pick.answer.withLock { $0 = "opus" }
            pick.reason.withLock { $0 = reason }
            var request = Self.request(w, prompt: "design the new storage layer")
            request.resumeOf = first.rawValue
            let started = try await w.coordinator.start(request)
            #expect(try RunResumeTests.argv(w, started.runId).contains(expected))
            #expect(pick.asks.withLock { $0.last } == false)
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        }
    }

    /// Security negative test: a task text that looks like an option, holds newlines or holds
    /// `--` stays one argument, the last one, right after `--`.
    @Test func aPromptIsNeverAnOptionOrASecondArgument() async throws {
        for text in ["-rf /", "--dangerously-skip-permissions", "a\nb\n--model x", "-- --x", "\n"] {
            let w = Self.world(nil)
            w.config.set(FrozenRunConfig(configHash: "h"))
            _ = try await w.coordinator.start(Self.request(w, prompt: text))
            let argv = try RunAgentModelTests.argv(w)
            #expect(argv == ["claude", "--", text], "\(text.debugDescription)")
            w.agentExits()
        }
    }

    /// Security negative test: a prompt with NUL or over the limit cannot be made, and a request
    /// that carries one does not decode.
    @Test func aPromptWithNulOrOverTheLimitIsRefused() throws {
        #expect(RunPrompt("a\0b") == nil)
        #expect(RunPrompt(String(repeating: "a", count: RunPrompt.maxBytes + 1)) == nil)
        #expect(RunPrompt(String(repeating: "a", count: RunPrompt.maxBytes)) != nil)
        for bad in ["a\u{0}b", String(repeating: "a", count: RunPrompt.maxBytes + 1)] {
            let json = try JSONEncoder().encode(["text": bad])
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(RunPrompt.self, from: json)
            }
        }
    }

    /// Security negative test: an agent whose definition names no `promptArgs` takes no task
    /// text; the start is refused before a run exists, and the message does not quote the text.
    @Test func anAgentWithoutPromptArgsRefusesAPrompt() async throws {
        let w = World(modelOptions: Self.options)
        w.config.set(FrozenRunConfig(configHash: "h"))
        do {
            _ = try await w.coordinator.start(Self.request(w, prompt: Self.marker))
            Issue.record("the start was not refused")
        } catch {
            #expect(error.code == .configInvalid)
            #expect(!error.message.contains(Self.marker))
        }
        #expect(w.records.runs.isEmpty)
        #expect(!w.daemonLogLines.joined().contains(Self.marker))
    }

    /// Security negative test: the task text shows in no stored row, host event, progress
    /// line, daemon log line or picked step.
    @Test func theTaskTextShowsNowhere() async throws {
        let pick = FakeModelPick(answer: "sonnet")
        let w = Self.world(pick)
        w.config.set(Self.auto())
        let started = try await w.coordinator.start(Self.request(w, prompt: Self.marker)) { line in
            w.progress.withLock { $0.append(line.text) }
        }
        #expect(try RunAgentModelTests.argv(w).last == Self.marker)
        let row = try #require(w.records.run(started.runId))
        #expect(!String(describing: row).contains(Self.marker))
        #expect(!w.records.hostSummaries.withLock { $0 }.joined().contains(Self.marker))
        #expect(!w.progressLines.joined().contains(Self.marker))
        #expect(!w.daemonLogLines.joined().contains(Self.marker))
        #expect(!started.warnings.joined().contains(Self.marker))
        let step = try #require(pick.applied.withLock { $0.first?.0.step })
        #expect(!String(describing: step.event(runId: started.runId, at: 1)).contains(Self.marker))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
        #expect(!w.daemonLogLines.joined().contains(Self.marker))
    }
}
