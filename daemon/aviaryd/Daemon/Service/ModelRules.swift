import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation
import GRDB

// Model Auto (amendment C69): the candidates, the rule pick from the project's history, and
// the pick of the model on this Mac from the task text.
//
// Spike S17 (macOS 27.2.1, this SDK): `DynamicGenerationSchema(name:anyOf:)` with a list of
// strings, made into a `GenerationSchema`, makes the on-device model answer one name of the
// list, read with `GeneratedContent.value(String.self)`; about 0.35 s a pick after a first call
// of about 3 s. Of 10 sample tasks it sent one hard task up a class and the other nine to the
// same middle model, so its answer is a hint: it is used only when it equals one candidate
// exactly, and every other outcome gives the rule pick.

/// One earlier run of the project and agent, newest first, for the rule pick.
struct ModelHistoryEntry: Sendable, Equatable {
    var model: String
    /// `run.agent.effort` of the run, when set.
    var effort: String?
    /// The most context tokens of the run's newest requests, when known.
    var peakTokens: Int64?
    /// True when the run ended `completed`.
    var finished: Bool
}

enum ModelRules {
    /// The most earlier runs read.
    static let historyLimit = 20
    /// The newest context events read per earlier run, for its tokens.
    static let tokenEventsPerRun = 50
    /// The number of light runs in a row that lets the pick go one class cheaper.
    static let lightRunCount = 3
    /// Spec is silent: a run whose context stayed under this many tokens is light.
    static let lightTokens: Int64 = 60_000
    /// The most bytes of the task text the model on this Mac reads (ruling A3).
    static let maxPromptBytes = 2000

    /// The candidates: the definition's `models` in their order, each once, valid names only,
    /// limited to the cost class of the project's costliest model in `history` and below.
    /// The definitions have no cost order of their own, so the order of the `models` list is
    /// taken as the cost order, costliest first. Spec is silent on "the project's default cost
    /// class": it is the costliest model the project's recent runs used; with no such run every
    /// model is a candidate.
    static func candidates(models: [String], history: [ModelHistoryEntry]) -> [String] {
        var list: [String] = []
        for model in models where AgentModelValue.isValid(model) && !list.contains(model) {
            list.append(model)
        }
        let used = Set(history.map(\.model))
        guard let top = list.firstIndex(where: { used.contains($0) }) else { return list }
        return Array(list[top...])
    }

    /// Words of a task that asks for design or complex work (amendment C78; owner, 6 December
    /// 2026), in English, Persian and Persian in Latin letters, matched in lower case.
    static let designWords = [
        "design", "architect", "complex", "trade-off", "tradeoff", "redesign", "plan the",
        "tarahi", "pichide", "memari", "طراحی", "معماری", "پیچیده",
    ]

    /// True when `text` names design or complex work.
    static func asksForDesign(_ text: String) -> Bool {
        let lower = excerpt(text).lowercased()
        return designWords.contains { lower.contains($0) }
    }

    /// The strongest model of `models` (all valid models, not only the candidates, so a
    /// project that ran cheaper models can still reach it): the Fable one, else the first.
    static func strongest(_ models: [String]) -> String? {
        let valid = models.filter(AgentModelValue.isValid)
        return valid.first { $0.lowercased().contains("fable") } ?? valid.first
    }

    /// The model with no earlier run (amendment C78): the Sonnet candidate, else the middle
    /// one of the list, so a first run does not start on the costliest model.
    static func middle(_ candidates: [String]) -> String? {
        guard !candidates.isEmpty else { return nil }
        return candidates.first { $0.lowercased().contains("sonnet") }
            ?? candidates[candidates.count / 2]
    }

    /// The rule pick among `candidates` from `history` (newest first). No run of a candidate:
    /// the middle candidate (amendment C78). The newest run did not finish: one class costlier, when there is
    /// one. The newest `lightRunCount` runs were all of that model, finished, light and with no
    /// effort set: one class cheaper, when there is one. Otherwise the newest run's model.
    /// Spec is silent on the effort: a run with an effort set is never light, since the person
    /// asked for more work. Nil only when there is no candidate.
    static func rulePick(candidates: [String], history: [ModelHistoryEntry])
        -> (model: String, reason: ModelPickReason)?
    {
        guard let middle = middle(candidates) else { return nil }
        let known = history.filter { candidates.contains($0.model) }
        guard let newest = known.first, let index = candidates.firstIndex(of: newest.model) else {
            return (middle, .middleDefault)
        }
        if !newest.finished {
            return index > 0
                ? (candidates[index - 1], .steppedUp) : (newest.model, .keptFromHistory)
        }
        let recent = known.prefix(lightRunCount)
        let light =
            recent.count == lightRunCount
            && recent.allSatisfy { entry in
                entry.model == newest.model && entry.finished && entry.effort == nil
                    && (entry.peakTokens.map { $0 < lightTokens } ?? false)
            }
        if light, index + 1 < candidates.count {
            return (candidates[index + 1], .steppedDown)
        }
        return (newest.model, .keptFromHistory)
    }

    /// The first `maxPromptBytes` bytes of `text`, cut at a character's end.
    static func excerpt(_ text: String) -> String {
        guard text.utf8.count > maxPromptBytes else { return text }
        var out = ""
        var bytes = 0
        for character in text {
            let size = character.utf8.count
            guard bytes + size <= maxPromptBytes else { break }
            out.append(character)
            bytes += size
        }
        return out
    }

    /// What the model on this Mac reads: the candidates and the excerpt of the task text.
    static func localPrompt(excerpt: String, candidates: [String]) -> String {
        "Models, from the most capable and costly to the least: "
            + candidates.joined(separator: ", ") + ".\nTask:\n" + excerpt
    }

    /// `answer` when it equals one of `candidates` exactly, else nil.
    static func accept(_ answer: String, among candidates: [String]) -> String? {
        candidates.first { $0 == answer }
    }
}

/// Model Auto over the database and the model on this Mac (amendment C69). Nothing here throws
/// to the run start, and no text of the task is written to an event, a log line or an error.
struct LiveModelPick: RunModelPicking {
    let database: AviaryDatabase
    let now: @Sendable () -> EpochMicroseconds
    /// The model on this Mac. The daemon passes `LocalModelRanker`.
    var ranker: any AdviceRanker = UnavailableRanker()
    /// The end of the wait for the model (ruling A4: 8 seconds); a test injects its own.
    var deadline = AdviceRankDeadline.standard
    /// Reads the history of a project and agent; a test injects one. Nil: the database.
    var readHistory:
        (@Sendable (_ projectId: String, _ agentId: String) async -> [ModelHistoryEntry])?

    func pick(
        projectId: String, agentId: String, models: [String], prompt: RunPrompt?,
        askModel: Bool = true
    ) async -> RunModelPick? {
        // Amendment C78: design or complex work goes to the strongest model, by rule.
        if let prompt, ModelRules.asksForDesign(prompt.text),
            let model = ModelRules.strongest(models)
        {
            return RunModelPick(model: model, reason: .designTask)
        }
        let history: [ModelHistoryEntry]
        if let readHistory {
            history = await readHistory(projectId, agentId)
        } else {
            history = await storedHistory(projectId: projectId, agentId: agentId)
        }
        let candidates = ModelRules.candidates(models: models, history: history)
        guard let rule = ModelRules.rulePick(candidates: candidates, history: history) else {
            return nil
        }
        let rulePick = RunModelPick(model: rule.model, reason: rule.reason)
        guard askModel, let prompt, candidates.count >= 2 else { return rulePick }
        let excerpt = ModelRules.excerpt(prompt.text)
        let text = ModelRules.localPrompt(excerpt: excerpt, candidates: candidates)
        guard let answer = await deadline.askModel(ranker, prompt: text, candidates: candidates),
            let model = ModelRules.accept(answer.text, among: candidates)
        else { return rulePick }
        let version =
            AdvisorStep.isValidModelVersion(answer.modelVersion)
            ? answer.modelVersion : LocalModelRanker.modelVersion(from: answer.modelVersion)
        return RunModelPick(
            model: model, reason: .chosenFromPrompt, provider: .localModel,
            modelVersion: version, inputBytes: Int64(excerpt.utf8.count),
            durationMs: max(0, answer.durationMs))
    }

    func recordApplied(_ pick: RunModelPick, run: RunID) async {
        try? await LiveAdvice.appendStep(pick.step, run: run, at: now(), database)
    }

    /// The newest ended runs of the project and agent whose model is known, newest first.
    private func storedHistory(projectId: String, agentId: String) async -> [ModelHistoryEntry] {
        let ended: [RunState] = [.completed, .failed, .interrupted]
        let arguments: StatementArguments = [
            projectId, agentId, ended[0].rawValue, ended[1].rawValue, ended[2].rawValue,
            ModelRules.historyLimit,
        ]
        let runs =
            (try? await database.read { db in
                try Run.fetchAll(
                    db,
                    sql: "SELECT * FROM runs WHERE projectId = ? AND agentId = ? "
                        + "AND state IN (?, ?, ?) ORDER BY id DESC LIMIT ?",
                    arguments: arguments)
            }) ?? []
        var out: [ModelHistoryEntry] = []
        for run in runs where run.projectId == projectId && run.agentId == agentId {
            guard let model = ModelAuto.recordedModel(of: run) else { continue }
            let id = run.id
            let events =
                (try? await database.read { db in
                    try db.newestEvents(
                        run: id, count: ModelRules.tokenEventsPerRun, kinds: [.context])
                }) ?? []
            out.append(
                ModelHistoryEntry(
                    model: model, effort: Self.effort(of: run),
                    peakTokens: ContextAdvice.peakTokens(events: events),
                    finished: run.state == .completed))
        }
        return out
    }

    /// `run.agent.effort` of a run's frozen configuration.
    static func effort(of run: Run) -> String? {
        guard case .object(let root)? = run.effectiveConfig,
            case .object(let section)? = root["run"], case .object(let agent)? = section["agent"],
            case .string(let effort)? = agent["effort"]
        else { return nil }
        return effort
    }
}
