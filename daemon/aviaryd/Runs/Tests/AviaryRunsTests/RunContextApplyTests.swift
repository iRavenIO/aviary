import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The apply level of `auto.context` at a run's start (rulings B1 to B4 of
/// `context-stage4-plan.md`), with a fake source of the earlier run. Each condition of B2 is
/// checked alone; a failed condition starts the run exactly as without apply.
@Suite struct RunContextApplyTests {
    /// A fake source: gives `choice` and records what it was asked and what was recorded.
    final class FakeSource: RunContextApplying {
        let choice: ContextApplyChoice?
        private let asked = Mutex<[(String, String, ClosedRange<Int>)]>([])
        private let recorded = Mutex<[(ContextApplyChoice, RunID)]>([])

        init(_ choice: ContextApplyChoice?) { self.choice = choice }

        func candidate(projectId: String, agentId: String, sizeRange: ClosedRange<Int>) async
            -> ContextApplyChoice?
        {
            asked.withLock { $0.append((projectId, agentId, sizeRange)) }
            return choice
        }

        func recordApplied(_ choice: ContextApplyChoice, run: RunID) async {
            recorded.withLock { $0.append((choice, run)) }
        }

        var askedCount: Int { asked.withLock { $0.count } }
        var lastAsked: (String, String, ClosedRange<Int>)? { asked.withLock { $0.last } }
        var recordedRuns: [RunID] { recorded.withLock { $0.map(\.1) } }
    }

    static let often = ContextSuggestion(
        id: .compactsOften, signals: [AdviceSignal(.compactions, 2)],
        action: .setContextSize(400_000))

    static func choice(_ tokens: Int = 400_000) -> ContextApplyChoice {
        var suggestion = often
        suggestion.action = .setContextSize(tokens)
        return ContextApplyChoice(
            suggestion: suggestion, tokens: tokens, sourceRun: RunID(generator: ULIDGenerator()))
    }

    static func effective(level: String?, provider: String? = nil) -> RecordJSON {
        var auto: [String: RecordJSON] = [:]
        if let level { auto["context"] = .string(level) }
        if let provider { auto["provider"] = .string(provider) }
        return .object(["auto": .object(auto)])
    }

    private func world(
        _ source: FakeSource, context: AgentDefinition.Context? = RunContextSizeTests.context
    ) -> World {
        World(modelOptions: RunAgentModelTests.options, context: context, contextApply: source)
    }

    private func size(_ w: World) -> RecordJSON? {
        guard case .object(let stats)? = w.onlyRun?.stats,
            case .object(let context)? = stats["context"]
        else { return nil }
        return context["size"]
    }

    /// Starts a run with `config` and the request, and returns the argv the agent got.
    private func start(
        _ w: World, _ config: FrozenRunConfig, requestSize: String? = nil
    ) async throws -> [String] {
        w.config.set(config)
        var request = w.request()
        request.contextSize = requestSize
        _ = try await w.coordinator.start(request) { _ in }
        let argv = try RunAgentModelTests.argv(w)
        w.agentExits()
        return argv
    }

    @Test func applyStartsTheRunWithTheSizeAndRecordsIt() async throws {
        for resolved in [nil, "auto"] as [String?] {
            let source = FakeSource(Self.choice())
            let w = world(source)
            let argv = try await start(
                w,
                FrozenRunConfig(
                    effectiveConfig: Self.effective(level: "apply"), configHash: "h",
                    contextSize: resolved))
            #expect(argv == ["claude", "--autocompact", "400000", "--version"])
            #expect(size(w) == .string("400000"))
            #expect(source.lastAsked?.0 == w.onlyRun?.projectId)
            #expect(source.lastAsked?.1 == "claude-code")
            #expect(source.lastAsked?.2 == 150_000...900_000)
            #expect(source.recordedRuns == [try #require(w.onlyRun?.id)])
        }
    }

    /// Amendment C76: with the Auto model the size is Auto too, so a run with no
    /// `auto.context` level is treated as under `apply`; without Auto nothing is asked.
    @Test func theAutoModelLetsAviaryDecideTheSize() async throws {
        let source = FakeSource(Self.choice())
        let w = World(
            modelOptions: RunAgentModelTests.options, context: RunContextSizeTests.context,
            contextApply: source, modelPick: FakeModelPick(answer: "sonnet"))
        var config = FrozenRunConfig(configHash: "h", agentModel: "auto")
        config.effectiveConfig = Self.effective(level: "off")
        w.config.set(config)
        _ = try await w.coordinator.start(w.request()) { _ in }
        #expect(source.askedCount == 1)
        #expect(size(w) == .string("400000"))
        w.agentExits()
    }

    /// Security negative test: `suggest`, `off` or no level applies nothing and does not ask.
    @Test func suggestOrOffAppliesNothing() async throws {
        for level in ["suggest", "off", nil, "Apply"] as [String?] {
            let source = FakeSource(Self.choice())
            let w = world(source)
            let argv = try await start(
                w,
                FrozenRunConfig(effectiveConfig: Self.effective(level: level), configHash: "h"))
            #expect(argv == ["claude", "--version"], "\(String(describing: level))")
            #expect(size(w) == .string("auto"))
            #expect(source.askedCount == 0)
            #expect(source.recordedRuns.isEmpty)
        }
    }

    /// Security negative test: a size from the Global or Project level wins.
    @Test func aSizeFromAFileWins() async throws {
        let source = FakeSource(Self.choice())
        let w = world(source)
        let argv = try await start(
            w,
            FrozenRunConfig(
                effectiveConfig: Self.effective(level: "apply"), configHash: "h",
                contextSize: "250000"))
        #expect(argv == ["claude", "--autocompact", "250000", "--version"])
        #expect(source.askedCount == 0)
        #expect(source.recordedRuns.isEmpty)
    }

    /// Security negative test: a size in the start request wins.
    @Test func aSizeInTheStartRequestWins() async throws {
        for requested in ["300000", "auto"] {
            let source = FakeSource(Self.choice())
            let w = world(source)
            // The Run level wins the fold, so the resolved value is the request's.
            let argv = try await start(
                w,
                FrozenRunConfig(
                    effectiveConfig: Self.effective(level: "apply"), configHash: "h",
                    contextSize: requested),
                requestSize: requested)
            let expected =
                requested == "auto"
                ? ["claude", "--version"] : ["claude", "--autocompact", requested, "--version"]
            #expect(argv == expected)
            #expect(source.askedCount == 0)
            #expect(source.recordedRuns.isEmpty)
        }
    }

    /// Security negative test: an agent without a size control gets nothing.
    @Test func anAgentWithoutASizeControlGetsNothing() async throws {
        let controls: [AgentDefinition.Context?] = [
            nil, AgentDefinition.Context(compactCommand: "/compact"),
            AgentDefinition.Context(sizeArgs: ["--autocompact", "{size}"]),
        ]
        for context in controls {
            let source = FakeSource(Self.choice())
            let w = world(source, context: context)
            let argv = try await start(
                w, FrozenRunConfig(effectiveConfig: Self.effective(level: "apply"), configHash: "h")
            )
            #expect(argv == ["claude", "--version"])
            #expect(source.askedCount == 0)
            #expect(source.recordedRuns.isEmpty)
        }
    }

    /// Security negative test: a candidate outside the agent's range, or whose action does not
    /// match its size, is not applied and the run starts as without apply.
    @Test func aCandidateOutsideTheRangeIsNotApplied() async throws {
        var mismatched = Self.choice(400_000)
        mismatched.suggestion.action = .setContextSize(500_000)
        var compact = Self.choice(400_000)
        compact.suggestion.action = .compactNow
        for choice in [Self.choice(1_000_000), Self.choice(149_999), mismatched, compact] {
            let source = FakeSource(choice)
            let w = world(source)
            let argv = try await start(
                w, FrozenRunConfig(effectiveConfig: Self.effective(level: "apply"), configHash: "h")
            )
            #expect(argv == ["claude", "--version"])
            #expect(size(w) == .string("auto"))
            #expect(source.askedCount == 1)
            #expect(source.recordedRuns.isEmpty)
        }
    }

    /// Security negative test: no earlier run, or one that cannot be read (the source gives
    /// nil), starts the run as without apply.
    @Test func noCandidateStartsTheRunAsWithoutApply() async throws {
        let source = FakeSource(nil)
        let w = world(source)
        let argv = try await start(
            w, FrozenRunConfig(effectiveConfig: Self.effective(level: "apply"), configHash: "h"))
        #expect(argv == ["claude", "--version"])
        #expect(size(w) == .string("auto"))
        #expect(source.recordedRuns.isEmpty)
    }

    /// Security negative test (ruling B6): `auto.provider = local-model` changes nothing in
    /// what is applied.
    @Test func theProviderChangesNothing() async throws {
        for provider in ["rules", "local-model"] {
            let source = FakeSource(Self.choice())
            let w = world(source)
            let argv = try await start(
                w,
                FrozenRunConfig(
                    effectiveConfig: Self.effective(level: "apply", provider: provider),
                    configHash: "h"))
            #expect(argv == ["claude", "--autocompact", "400000", "--version"])
        }
    }

    /// Security negative test (review L1): the agent's size switch in the person's own
    /// arguments, from `run.agent.arguments` or the start request, in either form, is the
    /// person's size; nothing is applied and the source is not asked. A different switch that
    /// only starts with the same letters does not count.
    @Test func aSizeSwitchInThePersonsArgumentsWins() async throws {
        let cases: [(config: [String], request: [String], applies: Bool)] = [
            (["--autocompact", "300000"], ["--version"], false),
            ([], ["--autocompact=300000"], false),
            ([], ["--version", "--autocompact", "300000"], false),
            (["--autocompact-other"], ["--version"], true),
        ]
        for item in cases {
            let source = FakeSource(Self.choice())
            let w = world(source)
            w.config.set(
                FrozenRunConfig(
                    agentArguments: item.config, effectiveConfig: Self.effective(level: "apply"),
                    configHash: "h"))
            _ = try await w.coordinator.start(w.request(arguments: item.request)) { _ in }
            let argv = try RunAgentModelTests.argv(w)
            w.agentExits()
            let label = "\(item.config) \(item.request)"
            #expect(source.askedCount == (item.applies ? 1 : 0), "\(label)")
            #expect(source.recordedRuns.count == (item.applies ? 1 : 0), "\(label)")
            #expect(argv.contains("400000") == item.applies, "\(label)")
        }
    }

    /// Review L2: a resumed run continues a conversation; it gets no applied size and the
    /// source is not asked.
    @Test func aResumedRunGetsNothing() async throws {
        let source = FakeSource(Self.choice())
        let w = World(
            persist: RunResumeTests.persist, resumeArgs: RunResumeTests.resume,
            continueArgs: ["--continue"], modelOptions: RunAgentModelTests.options,
            context: RunContextSizeTests.context, contextApply: source)
        let first = try await RunResumeTests.firstRun(
            w, files: [".claude/projects/-work/\(RunResumeTests.session).jsonl"])
        w.config.set(
            FrozenRunConfig(effectiveConfig: Self.effective(level: "apply"), configHash: "h"))
        w.vms.script.withLock { $0.collectFrames = RunResumeTests.frames([]) }
        let started = try await w.coordinator.start(RunResumeTests.resuming(w, first.rawValue))
        let argv = try RunResumeTests.argv(w, started.runId)
        #expect(argv.contains("--resume"))
        #expect(!argv.contains("--autocompact"))
        #expect(source.askedCount == 0)
        #expect(source.recordedRuns.isEmpty)
    }

    @Test func theLevelIsReadStrictly() {
        #expect(ContextApply.level(of: Self.effective(level: "apply")) == .apply)
        #expect(ContextApply.level(of: Self.effective(level: "APPLY")) == .off)
        #expect(ContextApply.level(of: .object([:])) == .off)
        #expect(ContextApply.level(of: .object(["auto": .string("apply")])) == .off)
    }
}
