import AviaryKit
import Foundation
import Testing

@testable import aviaryd

// The real on-device model, asked once. It runs only with AVIARY_REAL_MODEL=1, because the
// answer depends on the Mac: the model may be absent, switched off or not ready. It reads no
// run and no folder of Aviary.
struct LocalModelRankerRealTests {
    static let enabled = ProcessInfo.processInfo.environment["AVIARY_REAL_MODEL"] == "1"

    @Test(.enabled(if: enabled))
    func theRealModelPicksOneOfTheGivenSuggestions() async throws {
        let suggestions = [
            ContextSuggestion(
                id: .lowCacheReuse,
                signals: [AdviceSignal(.cacheReadPercent, 12), AdviceSignal(.requests, 14)]),
            ContextSuggestion(
                id: .passedWarnMark,
                signals: [AdviceSignal(.usedPercent, 83), AdviceSignal(.warnAt, 70)]),
            ContextSuggestion(
                id: .toolOutputFills, signals: [AdviceSignal(.toolResultsPercent, 61)]),
        ]
        let ids = suggestions.map(\.id)
        let prompt = try #require(AdviceRanking.prompt(suggestions))
        let ranker = LocalModelRanker()
        let answer = try await ranker.rank(prompt: prompt, among: ids)
        let picked = AdviceRanking.pick(answer: answer.text, among: ids)
        print("real model: \(answer.text) in \(answer.durationMs) ms, \(answer.modelVersion)")
        #expect(picked != nil || answer.text == AdviceRanking.noneAnswer)
        #expect(AdvisorStep.isValidModelVersion(answer.modelVersion))
    }
}
