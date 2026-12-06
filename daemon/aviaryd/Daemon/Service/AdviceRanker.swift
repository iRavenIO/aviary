import AviaryKit
import Foundation

/// What a model answered to one prompt (ruling A4 of `context-stage4-plan.md`). The text is
/// checked by `AdviceRanking.pick` and is never stored or shown.
struct AdviceRankerAnswer: Sendable, Equatable {
    /// The raw answer: one suggestion id, `none`, or anything the model made.
    var text: String
    var modelVersion: String
    var durationMs: Int64
}

/// Why a ranker gave no answer. Each one means "fall back to the rules".
enum AdviceRankerError: Error, Equatable {
    /// The model is not on this Mac, not enabled, or not ready.
    case unavailable
    /// The model refused, failed or gave something else.
    case failed
}

/// A model that picks which suggestion to show first. The daemon's own is
/// `LocalModelRanker`; tests use a fake.
protocol AdviceRanker: Sendable {
    /// The version written in the `advisor` event, also when `rank` throws.
    var modelVersion: String { get }
    /// Asks the model about `prompt`, whose suggestions are `ids`. Throws when there is no
    /// answer.
    func rank(prompt: String, among ids: [SuggestionID]) async throws -> AdviceRankerAnswer
    /// Asks the model which of `candidates` fits the task in `prompt` (model Auto, amendment
    /// C69). The answer is used only when it equals one candidate exactly. Throws when there
    /// is no answer.
    func pickModel(prompt: String, among candidates: [String]) async throws -> AdviceRankerAnswer
}

extension AdviceRanker {
    /// A ranker that does not pick models always falls back to the rules.
    func pickModel(prompt: String, among candidates: [String]) async throws -> AdviceRankerAnswer {
        throw AdviceRankerError.unavailable
    }
}

/// The ranker of a daemon with no model: it always falls back.
struct UnavailableRanker: AdviceRanker {
    var modelVersion: String { LocalModelRanker.osModelVersion }

    func rank(prompt: String, among ids: [SuggestionID]) async throws -> AdviceRankerAnswer {
        throw AdviceRankerError.unavailable
    }
}

/// The end of the wait for a model's answer (ruling A4: 8 seconds). It returns when the time is
/// up; cancelling it ends it early. A test injects one that returns at once or never.
struct AdviceRankDeadline: Sendable {
    let wait: @Sendable () async -> Void

    /// The 8 seconds of ruling A4.
    static let seconds: Int64 = 8
    static let standard = AdviceRankDeadline { try? await Task.sleep(for: .seconds(seconds)) }

    /// Runs `ranker` and returns its answer, or nil when it throws or the deadline comes first.
    /// It returns at the deadline even when the ranker does not stop; the ranker's task is
    /// cancelled.
    func ask(_ ranker: any AdviceRanker, prompt: String, ids: [SuggestionID]) async
        -> AdviceRankerAnswer?
    {
        await race { try await ranker.rank(prompt: prompt, among: ids) }
    }

    /// As `ask`, for the model pick of model Auto (amendment C69).
    func askModel(_ ranker: any AdviceRanker, prompt: String, candidates: [String]) async
        -> AdviceRankerAnswer?
    {
        await race { try await ranker.pickModel(prompt: prompt, among: candidates) }
    }

    /// The answer of `call`, or nil when it throws or the deadline comes first.
    private func race(_ call: @escaping @Sendable () async throws -> AdviceRankerAnswer) async
        -> AdviceRankerAnswer?
    {
        let gate = FirstResult()
        let work = Task {
            gate.finish(try? await call())
        }
        let timer = Task {
            await wait()
            gate.finish(nil)
        }
        let answer = await gate.value()
        work.cancel()
        timer.cancel()
        return answer
    }
}

/// The first of two results; the second is ignored.
private final class FirstResult: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var result: AdviceRankerAnswer?
    private var waiter: CheckedContinuation<AdviceRankerAnswer?, Never>?

    func finish(_ value: AdviceRankerAnswer?) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        result = value
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }

    func value() async -> AdviceRankerAnswer? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if done {
                let result = result
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

/// Ruling A6: one model call per run and per set of suggestion ids, kept in memory, and at
/// most `maxCallsPerRun` calls per run. Two asks for the same set at once share one call.
actor AdviceRankCache {
    /// The most model calls one run may make.
    static let maxCallsPerRun = 20

    /// The model's pick per run and per sorted id set; nil inside means it fell back.
    private var picks: [RunID: [String: Task<SuggestionID?, Never>]] = [:]
    private var calls: [RunID: Int] = [:]

    /// The pick for `ids` of `run`: the stored one, or the one `call` makes when the run has
    /// calls left. Nil when the run made `maxCallsPerRun` calls or the call fell back.
    func pick(
        _ run: RunID, ids: [SuggestionID], call: @escaping @Sendable () async -> SuggestionID?
    ) async -> SuggestionID? {
        let key = ids.map(\.rawValue).sorted().joined(separator: ",")
        if let known = picks[run]?[key] { return await known.value }
        guard calls[run, default: 0] < Self.maxCallsPerRun else { return nil }
        calls[run, default: 0] += 1
        let task = Task { await call() }
        picks[run, default: [:]][key] = task
        return await task.value
    }

    /// The number of model calls `run` made.
    func callCount(_ run: RunID) -> Int { calls[run, default: 0] }

    /// Forgets the run, when it is deleted.
    func forget(_ run: RunID) {
        picks[run] = nil
        calls[run] = nil
    }
}
