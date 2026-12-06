import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// Amendment C69: the rule pick and the pick of the model on this Mac, over a temporary database
// and a fake model. No test waits on a wall clock: the deadline is injected.

/// A model that answers what a test says, and keeps the prompts it read.
private final class FakeModelRanker: AdviceRanker, @unchecked Sendable {
    enum Mode {
        case answer(String)
        case fail(AdviceRankerError)
        case hang
    }

    let mode: Mode
    private let prompts = Mutex<[String]>([])
    init(_ mode: Mode) { self.mode = mode }
    var seen: [String] { prompts.withLock { $0 } }
    var modelVersion: String { "macOS-27.2.1-26B131" }

    func rank(prompt: String, among ids: [SuggestionID]) async throws -> AdviceRankerAnswer {
        throw AdviceRankerError.unavailable
    }

    func pickModel(prompt: String, among candidates: [String]) async throws
        -> AdviceRankerAnswer
    {
        prompts.withLock { $0.append(prompt) }
        switch mode {
        case .answer(let text):
            return AdviceRankerAnswer(text: text, modelVersion: modelVersion, durationMs: 300)
        case .fail(let error):
            throw error
        case .hang:
            for await _ in AsyncStream<Void>(Void.self, { _ in }) {}
            throw AdviceRankerError.failed
        }
    }
}

@Suite struct ModelRulesTests {
    static let models = ["opus", "sonnet", "haiku"]
    static let marker = "SECRET-TASK-TEXT-7f3a"

    static func entry(
        _ model: String, finished: Bool = true, tokens: Int64? = 10_000, effort: String? = nil
    ) -> ModelHistoryEntry {
        ModelHistoryEntry(model: model, effort: effort, peakTokens: tokens, finished: finished)
    }

    // MARK: Rules

    @Test func candidatesKeepTheListOrderAndStopAtTheCostliestUsed() {
        #expect(ModelRules.candidates(models: Self.models, history: []) == Self.models)
        #expect(
            ModelRules.candidates(models: Self.models, history: [Self.entry("sonnet")])
                == ["sonnet", "haiku"])
        // Security negative test: a name that could become an option never is a candidate.
        #expect(
            ModelRules.candidates(models: ["-x", "opus", "opus", "a b"], history: []) == ["opus"])
    }

    @Test func theRulePickFollowsTheHistory() {
        let c = Self.models
        #expect(ModelRules.rulePick(candidates: [], history: []) == nil)
        #expect(ModelRules.rulePick(candidates: c, history: [])! == ("sonnet", .middleDefault))
        let unfinished = [Self.entry("sonnet", finished: false)]
        #expect(ModelRules.rulePick(candidates: c, history: unfinished)! == ("opus", .steppedUp))
        let light = Array(repeating: Self.entry("sonnet"), count: 3)
        #expect(ModelRules.rulePick(candidates: c, history: light)! == ("haiku", .steppedDown))
        let effort = Array(repeating: Self.entry("sonnet", effort: "high"), count: 3)
        #expect(
            ModelRules.rulePick(candidates: c, history: effort)! == ("sonnet", .keptFromHistory))
        let heavy = Array(repeating: Self.entry("sonnet", tokens: 90_000), count: 3)
        #expect(
            ModelRules.rulePick(candidates: c, history: heavy)! == ("sonnet", .keptFromHistory))
    }

    @Test func theExcerptIsAtMost2000BytesAndEndsOnACharacter() {
        #expect(ModelRules.excerpt("short") == "short")
        let long = String(repeating: "\u{00E9}", count: 1500)
        let cut = ModelRules.excerpt(long)
        #expect(cut.utf8.count == 2000 && cut.allSatisfy { $0 == "\u{00E9}" })
        let odd = "a" + long
        #expect(ModelRules.excerpt(odd).utf8.count == 1999)
    }

    // MARK: The model on this Mac

    private struct Store {
        let root: URL
        let database: AviaryDatabase

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-model-rules-" + UUID().uuidString.lowercased(), isDirectory: true)
            let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            database = try AviaryDatabase(folder: folder)
        }

        func pick(
            _ ranker: FakeModelRanker, deadline: AdviceRankDeadline = .never,
            history: [ModelHistoryEntry] = []
        ) -> LiveModelPick {
            LiveModelPick(
                database: database, now: { 42 }, ranker: ranker, deadline: deadline,
                readHistory: { _, _ in history })
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func anAnswerInTheListIsTaken() async throws {
        let store = try Store()
        let ranker = FakeModelRanker(.answer("haiku"))
        let got = await store.pick(ranker).pick(
            projectId: "p", agentId: "a", models: Self.models, prompt: RunPrompt("rename a file"))
        #expect(got?.model == "haiku" && got?.reason == .chosenFromPrompt)
        #expect(got?.provider == .localModel)
        #expect(ranker.seen.count == 1 && ranker.seen[0].contains("rename a file"))
        await store.remove()
    }

    /// Security negative test: every outcome other than an exact list member gives the rule
    /// pick, never a name outside the candidates.
    @Test func everyOtherOutcomeFallsBackToTheRulePick() async throws {
        let store = try Store()
        let cases: [(FakeModelRanker, AdviceRankDeadline)] = [
            (FakeModelRanker(.fail(.failed)), .never),
            (FakeModelRanker(.fail(.unavailable)), .never),
            (FakeModelRanker(.hang), .passed),
            (FakeModelRanker(.answer("gpt-9")), .never),
            (FakeModelRanker(.answer("-x")), .never),
            (FakeModelRanker(.answer("Haiku")), .never),
            (FakeModelRanker(.answer("haiku\n")), .never),
            (FakeModelRanker(.answer("")), .never),
        ]
        for (ranker, deadline) in cases {
            let got = await store.pick(ranker, deadline: deadline).pick(
                projectId: "p", agentId: "a", models: Self.models, prompt: RunPrompt("x"))
            #expect(got?.model == "sonnet" && got?.reason == .middleDefault)
            #expect(got?.provider == .rules)
        }
        // An answer outside the narrowed candidates is refused too.
        let narrowed = await store.pick(
            FakeModelRanker(.answer("opus")), history: [Self.entry("sonnet")]
        ).pick(projectId: "p", agentId: "a", models: Self.models, prompt: RunPrompt("x"))
        #expect(narrowed?.model == "sonnet" && narrowed?.reason == .keptFromHistory)
        await store.remove()
    }

    @Test func withoutAPromptOrWithOneCandidateTheModelIsNotAsked() async throws {
        let store = try Store()
        let ranker = FakeModelRanker(.answer("haiku"))
        let none = await store.pick(ranker).pick(
            projectId: "p", agentId: "a", models: Self.models, prompt: nil)
        #expect(none?.model == "sonnet")
        let one = await store.pick(ranker).pick(
            projectId: "p", agentId: "a", models: ["opus"], prompt: RunPrompt("x"))
        #expect(one?.model == "opus")
        #expect(ranker.seen.isEmpty)
        await store.remove()
    }

    @Test func theModelReadsAt2000BytesOfTheTask() async throws {
        let store = try Store()
        let ranker = FakeModelRanker(.answer("haiku"))
        let text = String(repeating: "a", count: 3000)
        let got = await store.pick(ranker).pick(
            projectId: "p", agentId: "a", models: Self.models, prompt: RunPrompt(text))
        #expect(got?.inputBytes == 2000)
        #expect(ranker.seen.first?.contains(String(repeating: "a", count: 2001)) == false)
        await store.remove()
    }

    @Test func anEmptyDatabaseGivesTheMiddleModel() async throws {
        let store = try Store()
        let live = LiveModelPick(database: store.database, now: { 42 })
        let got = await live.pick(projectId: "p", agentId: "a", models: Self.models, prompt: nil)
        #expect(got?.model == "sonnet" && got?.reason == .middleDefault)
        // No Sonnet in the list: the middle of the list.
        #expect(ModelRules.middle(["a", "b", "c"]) == "b")
        #expect(ModelRules.middle([]) == nil)
        await store.remove()
    }

    /// Amendment C78: design or complex work goes to the strongest model of the full list, even
    /// after cheaper runs narrowed the candidates and even when the model is not asked.
    @Test func designWorkGoesToTheStrongestModel() async throws {
        let store = try Store()
        let ranker = FakeModelRanker(.answer("haiku"))
        let models = ["fable", "opus", "sonnet", "haiku"]
        for text in ["Design the sync layer", "a complex refactor", "tarahi kon", "طراحی صفحه"] {
            for ask in [true, false] {
                let got = await store.pick(ranker, history: [Self.entry("haiku")]).pick(
                    projectId: "p", agentId: "a", models: models, prompt: RunPrompt(text),
                    askModel: ask)
                #expect(got?.model == "fable" && got?.reason == .designTask)
            }
        }
        #expect(ranker.seen.isEmpty)
        // Plain work keeps the rules; without the model asked, the ranker is not read.
        let plain = await store.pick(ranker).pick(
            projectId: "p", agentId: "a", models: models, prompt: RunPrompt("fix the typo"),
            askModel: false)
        #expect(plain?.model == "sonnet" && plain?.reason == .middleDefault)
        #expect(ranker.seen.isEmpty)
        // Security negative test: an invalid name is never the strongest model.
        #expect(ModelRules.strongest(["-fable", "opus"]) == "opus")
        await store.remove()
    }

    /// Security negative test: the step written for the pick names the model and the reason and
    /// holds no text of the task.
    @Test func thePickedStepHoldsNoTaskText() async throws {
        let store = try Store()
        let got = try #require(
            await store.pick(FakeModelRanker(.answer("haiku"))).pick(
                projectId: "p", agentId: "a", models: Self.models,
                prompt: RunPrompt(Self.marker)))
        let event = try #require(got.step.event(runId: RunID(generator: ULIDGenerator()), at: 1))
        #expect(!String(describing: event).contains(Self.marker))
        let back = try #require(AdvisorStep(event: event))
        #expect(back.model == "haiku" && back.reason == .chosenFromPrompt)
        await store.remove()
    }
}

private func == (lhs: (model: String, reason: ModelPickReason), rhs: (String, ModelPickReason))
    -> Bool
{
    lhs.model == rhs.0 && lhs.reason == rhs.1
}
