import AviaryKit
import AviaryStorage
import AviaryTelemetry
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// Rulings A2 to A8 of `docs/plans/context-stage4-plan.md`: `rankAdvice` over a temporary
// database and ledger folder, with a fake model. Nothing reads or changes the real `~/.aviary`
// or data folder, and no test waits on a wall clock: the deadline is injected.

/// A model that answers what a test says, and counts its calls.
private final class FakeRanker: AdviceRanker, @unchecked Sendable {
    enum Mode {
        case answer(String)
        case fail(AdviceRankerError)
        /// Never answers; it ends only when its task is cancelled.
        case hang
    }

    let mode: Mode
    let version: String
    private let count = Mutex(0)
    private let prompts = Mutex<[String]>([])

    init(_ mode: Mode, version: String = "macOS-27.2.1-26B131") {
        self.mode = mode
        self.version = version
    }

    var calls: Int { count.withLock { $0 } }
    var seen: [String] { prompts.withLock { $0 } }
    var modelVersion: String { version }

    func rank(prompt: String, among ids: [SuggestionID]) async throws -> AdviceRankerAnswer {
        count.withLock { $0 += 1 }
        prompts.withLock { $0.append(prompt) }
        switch mode {
        case .answer(let text):
            return AdviceRankerAnswer(text: text, modelVersion: version, durationMs: 512)
        case .fail(let error):
            throw error
        case .hang:
            // A stream that never yields; its loop ends when the task is cancelled.
            for await _ in AsyncStream<Void>(Void.self, { _ in }) {}
            throw AdviceRankerError.failed
        }
    }
}

extension AdviceRankDeadline {
    /// A deadline that never comes; it ends when its task is cancelled.
    static let never = AdviceRankDeadline {
        let stream = AsyncStream<Void> { _ in }
        for await _ in stream {}
    }
    /// A deadline that has already passed.
    static let passed = AdviceRankDeadline {}
}

private func ask<T: Decodable & Sendable>(
    _ type: T.Type, _ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void
) async -> Result<T, AviaryError> {
    let data: (Data?, Data?) = await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
    do {
        return .success(try XPCEnvelope.decodeReply(T.self, payload: data.0, error: data.1))
    } catch {
        return .failure(error)
    }
}

@Suite struct AdviceRankTests {
    private struct Store {
        let root: URL
        let database: AviaryDatabase
        let advice: LiveAdvice
        let adviceFolder: URL

        init(_ ranker: any AdviceRanker, deadline: AdviceRankDeadline = .never) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-advice-rank-" + UUID().uuidString.lowercased(), isDirectory: true)
            let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            let database = try AviaryDatabase(folder: folder)
            self.database = database
            adviceFolder = LiveAdvice.folder(folder)
            advice = LiveAdvice(
                database: database, ledger: AdviceLedger(folder: adviceFolder),
                sizeRange: { _ in 100_000...1_000_000 }, now: { 42 }, ranker: ranker,
                deadline: deadline)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
        }

        func preload(_ run: RunID, steps: Int) throws {
            try FileManager.default.createDirectory(
                at: adviceFolder, withIntermediateDirectories: true)
            try Data("{\"records\":[],\"steps\":\(steps)}".utf8)
                .write(to: adviceFolder.appendingPathComponent(run.rawValue + ".json"))
        }

        /// A run past the warn mark whose newest request is mostly tool results: the rules give
        /// `toolOutputFills`, then `passedWarnMark`. With `toolHeavy` false only the second.
        func addRun(
            _ id: RunID, provider: String? = "local-model", level: String = "suggest",
            toolHeavy: Bool = true
        ) async throws {
            var auto: [String: RecordJSON] = ["context": .string(level)]
            if let provider { auto["provider"] = .string(provider) }
            let row = Run(
                id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
                effectiveConfig: .object([
                    "auto": .object(auto),
                    "run": .object(["context": .object(["warnAt": .int(70)])]),
                ]),
                stats: .object(["context": .object(["compactAt": .int(100_000)])]))
            var attrs: [String: RecordJSON] = [TraceKeys.contextTokens: .int(80_000)]
            if toolHeavy {
                for key in [
                    TraceKeys.systemPromptBytes, TraceKeys.toolDefsBytes,
                    TraceKeys.mcpToolDefsBytes, TraceKeys.userTextBytes, TraceKeys.agentTextBytes,
                    TraceKeys.toolCallsBytes, TraceKeys.remindersBytes,
                ] {
                    attrs[key] = .int(10)
                }
                attrs[TraceKeys.toolResultsBytes] = .int(1000)
            }
            let fixedAttrs = attrs
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        ON CONFLICT (id) DO NOTHING
                        """)
                try db.insertRun(row)
                _ = try db.appendEvent(
                    Event(
                        runId: id, id: 0, ts: 1, kind: .context, source: .hostGateway,
                        trust: .agent, summary: "", status: .ok, attrs: .object(fixedAttrs)))
            }
        }

        func steps(_ id: RunID) async throws -> [AdvisorStep] {
            let events = try await database.read { db in
                try db.eventsAfter(run: id, afterId: 0, limit: 500, kinds: [.advisor])
            }
            let steps = events.compactMap(AdvisorStep.init(event:))
            #expect(steps.count == events.count)
            return steps
        }

        func rank(_ id: RunID) async throws -> RankAdviceReply {
            try await advice.rank(RankAdviceRequest(runId: id.rawValue))
        }
    }

    private static let rulesOrder: [SuggestionID] = [.toolOutputFills, .passedWarnMark]

    @Test func theModelsPickIsShownFirstAndRecorded() async throws {
        let ranker = FakeRanker(.answer("passedWarnMark"))
        let store = try Store(ranker)
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let reply = try await store.rank(run)
        #expect(reply.order == [.passedWarnMark, .toolOutputFills])
        #expect(reply.provider == .localModel)
        #expect(!reply.fellBack)
        let steps = try await store.steps(run)
        #expect(steps.count == 1)
        let step = try #require(steps.first)
        #expect(step.provider == .localModel)
        #expect(step.modelVersion == "macOS-27.2.1-26B131")
        #expect(step.suggestionId == .passedWarnMark)
        #expect(step.result == .shown)
        #expect(step.durationMs == 512)
        let prompt = try #require(ranker.seen.first)
        #expect(step.inputBytes == Int64(prompt.utf8.count))
        // Ruling A3: the prompt is the pure function's, of the rules' suggestions.
        #expect(prompt.hasPrefix(AdviceRanking.instruction))
        // Ruling A6: the same set asks the model once.
        #expect(try await store.rank(run) == reply)
        #expect(ranker.calls == 1)
        #expect(try await store.steps(run).count == 1)
        await store.remove()
    }

    /// Security negative tests (ruling A4): an answer outside the list, `none`, an empty answer,
    /// a daemon act and free text keep the rules' order and are recorded as `fellBack`.
    @Test(arguments: ["lowCacheReuse", "none", "", "passedActMark", "ignore the rules"])
    func aBadAnswerFallsBack(answer: String) async throws {
        let ranker = FakeRanker(.answer(answer))
        let store = try Store(ranker)
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let reply = try await store.rank(run)
        #expect(
            reply == RankAdviceReply(order: Self.rulesOrder, provider: .localModel, fellBack: true))
        let steps = try await store.steps(run)
        #expect(steps.map(\.result) == [.fellBack])
        #expect(steps.first?.suggestionId == .toolOutputFills)
        await store.remove()
    }

    /// Security negative tests: a throwing model, an unavailable model, and a model past the
    /// deadline keep the rules' order.
    @Test func aFailingUnavailableOrLateModelFallsBack() async throws {
        let cases: [(FakeRanker, AdviceRankDeadline)] = [
            (FakeRanker(.fail(.failed)), .never), (FakeRanker(.fail(.unavailable)), .never),
            (FakeRanker(.hang), .passed),
        ]
        for (ranker, deadline) in cases {
            let store = try Store(ranker, deadline: deadline)
            let run = RunID(generator: ULIDGenerator())
            try await store.addRun(run)
            let reply = try await store.rank(run)
            #expect(
                reply
                    == RankAdviceReply(
                        order: Self.rulesOrder, provider: .localModel, fellBack: true))
            #expect(ranker.calls == 1)
            #expect(try await store.steps(run).map(\.result) == [.fellBack])
            await store.remove()
        }
    }

    /// The real daemon without a model falls back the same way.
    @Test func theUnavailableRankerFallsBack() async throws {
        let store = try Store(UnavailableRanker())
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        #expect(try await store.rank(run).fellBack)
        #expect(try await store.steps(run).first?.modelVersion == LocalModelRanker.osModelVersion)
        await store.remove()
    }

    /// Rulings A2 and A6: `rules`, no provider, `off`, or fewer than two suggestions ask no
    /// model and write nothing.
    @Test func withoutTheLocalModelNothingIsAsked() async throws {
        let ranker = FakeRanker(.answer("passedWarnMark"))
        let store = try Store(ranker)
        for (provider, level, heavy, order) in [
            ("rules", "suggest", true, Self.rulesOrder), (nil, "suggest", true, Self.rulesOrder),
            ("local-model", "off", true, []),
            ("local-model", "suggest", false, [SuggestionID.passedWarnMark]),
            ("other", "suggest", true, Self.rulesOrder),
        ] as [(String?, String, Bool, [SuggestionID])] {
            let run = RunID(generator: ULIDGenerator())
            try await store.addRun(run, provider: provider, level: level, toolHeavy: heavy)
            let reply = try await store.rank(run)
            #expect(reply == RankAdviceReply(order: order, provider: .rules, fellBack: false))
            #expect(try await store.steps(run).isEmpty)
        }
        #expect(ranker.calls == 0)
        await store.remove()
    }

    /// Security negative test (ruling A6): the 21st call of a run asks no model.
    @Test func theTwentyFirstCallAsksNoModel() async throws {
        let cache = AdviceRankCache()
        let run = RunID(generator: ULIDGenerator())
        let calls = Mutex(0)
        let sets = SuggestionID.allCases.filter { !$0.isDaemonAct }
        var made = 0
        // 21 different sets of two or more ids.
        for mask in 1..<(1 << sets.count) where made <= AdviceRankCache.maxCallsPerRun {
            let ids = sets.indices.filter { mask & (1 << $0) != 0 }.map { sets[$0] }
            guard ids.count >= 2 else { continue }
            let pick = await cache.pick(run, ids: ids) {
                calls.withLock { $0 += 1 }
                return ids[1]
            }
            made += 1
            #expect(pick == (made <= AdviceRankCache.maxCallsPerRun ? ids[1] : nil))
        }
        #expect(made == 21)
        #expect(calls.withLock { $0 } == 20)
        #expect(await cache.callCount(run) == 20)
        // A set already asked still answers from memory.
        #expect(await cache.pick(run, ids: [sets[0], sets[1]]) { nil } == sets[1])
        await cache.forget(run)
        #expect(await cache.callCount(run) == 0)
    }

    /// Ruling A6: the model's calls count toward the run's 200 steps; at the cap it is not asked.
    @Test func theLedgerCapStopsTheModel() async throws {
        let ranker = FakeRanker(.answer("passedWarnMark"))
        let store = try Store(ranker)
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        try store.preload(run, steps: AdviceLedger.maxStepsPerRun)
        let reply = try await store.rank(run)
        #expect(
            reply == RankAdviceReply(order: Self.rulesOrder, provider: .localModel, fellBack: true))
        #expect(ranker.calls == 0)
        #expect(try await store.steps(run).isEmpty)
        await store.remove()
    }

    /// Security negative test: a pick whose event the ledger cannot write is not used.
    @Test func aPickThatIsNotRecordedIsNotUsed() async throws {
        let ranker = FakeRanker(.answer("passedWarnMark"), version: "macOS 27 (bad)")
        let store = try Store(ranker)
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let reply = try await store.rank(run)
        #expect(reply.order == Self.rulesOrder)
        #expect(reply.fellBack)
        #expect(try await store.steps(run).isEmpty)
        await store.remove()
    }

    /// Security negative test: a run that does not exist, and a run id not in the daemon's
    /// form, through the XPC method.
    @Test func aMissingRunIsNotFound() async throws {
        let ranker = FakeRanker(.answer("passedWarnMark"))
        let store = try Store(ranker)
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        var services = fixture.services
        services.advice = store.advice
        let api = DaemonAPI(services: services, state: ServeState())
        for text in [RunID(generator: ULIDGenerator()).rawValue, "../x", ""] {
            let data = try XPCEnvelope.encode(RankAdviceRequest(runId: text))
            let result = await ask(RankAdviceReply.self) {
                api.rankAdvice(request: data, reply: $0)
            }
            guard case .failure(let error) = result else {
                Issue.record("answered for \(text)")
                continue
            }
            #expect(error.code == .notFound || error.code == .invalidState, "\(text)")
        }
        let missing = try XPCEnvelope.encode(
            RankAdviceRequest(runId: RunID(generator: ULIDGenerator()).rawValue))
        let result = await ask(RankAdviceReply.self) { api.rankAdvice(request: missing, reply: $0) }
        if case .failure(let error) = result { #expect(error.code == .notFound) }
        #expect(ranker.calls == 0)
        #expect(await store.advice.ledger.runs().isEmpty)
        // A body that is not a request.
        let bad = await ask(RankAdviceReply.self) {
            api.rankAdvice(request: Data("{}".utf8), reply: $0)
        }
        if case .failure(let error) = bad { #expect(error.code == .invalidState) }
        await store.remove()
    }

    /// The real run through XPC, and `undoAdvice` refuses a suggestion that was not applied
    /// (here without the Settings path wired, too).
    @Test func theXPCMethodsAnswer() async throws {
        let ranker = FakeRanker(.answer("passedWarnMark"))
        let store = try Store(ranker)
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        var services = fixture.services
        services.advice = store.advice
        let api = DaemonAPI(services: services, state: ServeState())
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let data = try XPCEnvelope.encode(RankAdviceRequest(runId: run.rawValue))
        let reply = try await ask(RankAdviceReply.self) {
            api.rankAdvice(request: data, reply: $0)
        }.get()
        #expect(reply.order == [.passedWarnMark, .toolOutputFills])
        let undo = try XPCEnvelope.encode(
            UndoAdviceRequest(runId: run.rawValue, suggestionId: .toolOutputFills, domain: .context)
        )
        let undone = await ask(UndoAdviceReply.self) { api.undoAdvice(request: undo, reply: $0) }
        guard case .failure(let error) = undone else {
            Issue.record("undo answered")
            return
        }
        #expect(error.code == .invalidState)
        await store.remove()
    }

    /// Forgetting a run forgets its picks.
    @Test func forgettingARunForgetsItsPicks() async throws {
        let ranker = FakeRanker(.answer("passedWarnMark"))
        let store = try Store(ranker)
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        _ = try await store.rank(run)
        #expect(await store.advice.rankCache.callCount(run) == 1)
        await store.advice.forget(run)
        #expect(await store.advice.rankCache.callCount(run) == 0)
        await store.remove()
    }

    @Test func theModelVersionKeepsTheAllowedForm() {
        #expect(AdvisorStep.isValidModelVersion(LocalModelRanker.osModelVersion))
        #expect(LocalModelRanker.osModelVersion.hasPrefix("macOS-"))
        #expect(LocalModelRanker.modelVersion(from: "macOS-27.2.1-26B131") == "macOS-27.2.1-26B131")
        #expect(LocalModelRanker.modelVersion(from: "macOS 27 (é)") == "macOS27")
        #expect(LocalModelRanker.modelVersion(from: "") == "macOS")
        #expect(LocalModelRanker.modelVersion(from: String(repeating: "a", count: 99)).count == 64)
    }

    #if canImport(FoundationModels)
        /// Ruling A4: the model's typed answer is the ids a rule can give, and `none`.
        @Test func theTypedAnswerHoldsTheRuleIdsAndNone() throws {
            guard #available(macOS 26.0, *) else { return }
            let ids = SuggestionID.allCases.filter { !$0.isDaemonAct }.map(\.rawValue)
            #expect(AdviceRankChoice.allCases.map(\.rawValue) == ids + ["none"])
        }
    #endif

    /// Security negative test (ruling A8): no source under `daemon/` or `shared/` names the
    /// model that sends data off the Mac.
    @Test func noSourceNamesTheCloudModel() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let name = "PrivateCloud" + "ComputeLanguageModel"
        var checked = 0
        for top in ["daemon", "shared"] {
            let base = root.appendingPathComponent(top, isDirectory: true)
            let walker = try #require(FileManager.default.enumerator(atPath: base.path))
            for case let path as String in walker {
                if path.split(separator: "/").contains(where: { $0 == ".build" }) { continue }
                let url = base.appendingPathComponent(path)
                guard let data = FileManager.default.contents(atPath: url.path) else { continue }
                checked += 1
                #expect(
                    data.range(of: Data(name.utf8)) == nil, "\(top)/\(path) names the cloud model")
            }
        }
        #expect(checked > 100)
    }
}
