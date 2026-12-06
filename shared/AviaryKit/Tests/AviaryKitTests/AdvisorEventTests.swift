import Foundation
import Testing

@testable import AviaryKit

/// The `advisor` event (amendment C45) holds names and numbers only, and the record holds only
/// its allowed keys.
@Suite struct AdvisorEventTests {
    private let run = RunID(generator: ULIDGenerator())

    private func stepEvent() throws -> Event {
        let step = AdvisorStep(domain: .context, suggestionId: .passedWarnMark, result: .shown)
        return try #require(step.event(runId: run, at: 5))
    }

    @Test func aStepRoundTrips() throws {
        let event = try stepEvent()
        #expect(event.kind == .advisor)
        #expect(event.source == .hostVM)
        #expect(event.trust == .host)
        #expect(event.summary == "Advice passedWarnMark shown")
        let back = try #require(AdvisorStep(event: event))
        #expect(back.suggestionId == .passedWarnMark)
        #expect(back.result == .shown)
        #expect(back.provider == .rules)
        #expect(back.modelVersion == nil)
        guard case .object(let attrs)? = event.attrs else {
            Issue.record("no attrs")
            return
        }
        #expect(Set(attrs.keys).isSubset(of: AdvisorStep.Key.all))
        #expect(attrs[AdvisorStep.Key.modelVersion] == nil)
    }

    /// Negative: a field outside the list, free text, is refused when decoded.
    @Test func anExtraTextFieldIsRefused() throws {
        var event = try stepEvent()
        guard case .object(var attrs)? = event.attrs else {
            Issue.record("no attrs")
            return
        }
        attrs["note"] = .string("free text from somewhere")
        event.attrs = .object(attrs)
        #expect(AdvisorStep(event: event) == nil)
    }

    @Test func otherChangesAreRefused() throws {
        let good = try stepEvent()
        var wrongTrust = good
        wrongTrust.trust = .agent
        #expect(AdvisorStep(event: wrongTrust) == nil)
        var wrongSummary = good
        wrongSummary.summary = "Advice passedWarnMark shown and more"
        #expect(AdvisorStep(event: wrongSummary) == nil)
        var withVersion = good
        if case .object(var attrs)? = withVersion.attrs {
            attrs[AdvisorStep.Key.modelVersion] = .string("v1")
            withVersion.attrs = .object(attrs)
        }
        #expect(AdvisorStep(event: withVersion) == nil, "rules carry no model version")
        var unknownResult = good
        if case .object(var attrs)? = unknownResult.attrs {
            attrs[AdvisorStep.Key.result] = .string("maybe")
            unknownResult.attrs = .object(attrs)
        }
        #expect(AdvisorStep(event: unknownResult) == nil)
        let mismatch = AdvisorStep(domain: .memory, suggestionId: .passedWarnMark, result: .shown)
        #expect(mismatch.event(runId: run, at: 1) == nil)
    }

    /// Negative: an unknown suggestion id, domain or result does not decode.
    @Test func theRequestDecodesOnlyClosedValues() throws {
        let request = ReportAdviceStepRequest(
            runId: run.rawValue, suggestionId: .passedWarnMark, domain: .context, result: .shown)
        let text = try #require(String(data: JSONEncoder().encode(request), encoding: .utf8))
        #expect(
            try JSONDecoder().decode(ReportAdviceStepRequest.self, from: Data(text.utf8)) == request
        )
        for (from, to) in [
            ("\"passedWarnMark\"", "\"somethingElse\""), ("\"context\"", "\"disk\""),
            ("\"shown\"", "\"maybe\""),
        ] {
            let bad = text.replacingOccurrences(of: from, with: to)
            #expect(bad != text)
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(ReportAdviceStepRequest.self, from: Data(bad.utf8))
            }
        }
    }

    /// Negative: the encoded record holds only the allowed keys.
    @Test func aRecordHoldsOnlyAllowedKeys() throws {
        let suggestion = ContextSuggestion(
            id: .compactsOften,
            signals: [AdviceSignal(.compactions, 2), AdviceSignal(.turnSpan, 4)],
            action: .setContextSize(400_000))
        var record = AdviceRecord(runId: run.rawValue, suggestion: suggestion, shownAt: 1)
        record.choice = .accepted
        record.choiceAt = 2
        record.outcome = AdviceOutcome(endState: .completed, peakContextTokens: 9, compactions: 2)
        let data = try JSONEncoder().encode(record)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // A context record has every key but the model's.
        #expect(Set(object.keys) == AdviceRecord.allowedKeys.subtracting(["candidateModel"]))
        let signals = try #require(object["signals"] as? [[String: Any]])
        for signal in signals { #expect(Set(signal.keys) == AdviceRecord.allowedSignalKeys) }
        let outcome = try #require(object["outcome"] as? [String: Any])
        #expect(Set(outcome.keys) == AdviceOutcome.allowedKeys)
        #expect(record.candidate == 400_000)
        #expect(record.action == .setContextSize)
    }

    /// A model record (amendment C69) holds the model name and only allowed keys.
    @Test func aModelRecordHoldsOnlyAllowedKeys() throws {
        let record = AdviceRecord(
            runId: run.rawValue, suggestionId: .compactsOften, domain: .model, signals: [],
            action: .setModel, shownAt: 1, candidateModel: "sonnet")
        let data = try JSONEncoder().encode(record)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys).isSubset(of: AdviceRecord.allowedKeys))
        #expect(object["candidateModel"] as? String == "sonnet")
        let back = try JSONDecoder().decode(AdviceRecord.self, from: data)
        #expect(back == record)
    }

    @Test func clientResultsAreTheThreeOnly() {
        #expect(AdviceResult.fromClient == [.shown, .accepted, .dismissed])
    }

    // Amendment C69: the model step names a valid model and a reason; other domains name none.
    @Test func aModelStepRoundTripsAndNeedsAValidNameAndAReason() throws {
        let run = RunID(generator: ULIDGenerator())
        let step = AdvisorStep(
            domain: .model, suggestionId: .modelAtStart, result: .applied, model: "sonnet",
            reason: .keptFromHistory)
        let event = try #require(step.event(runId: run, at: 5))
        let back = try #require(AdvisorStep(event: event))
        #expect(back.model == "sonnet" && back.reason == .keptFromHistory)
        #expect(back.domain == .model && back.suggestionId == .modelAtStart)
        // Security negative tests: a name that could become an option or carry text is refused.
        for bad in ["-x", "a b", "a\nb", "", String(repeating: "a", count: 65)] {
            var wrong = step
            wrong.model = bad
            #expect(wrong.event(runId: run, at: 5) == nil, "\(bad.debugDescription)")
        }
        var noReason = step
        noReason.reason = nil
        #expect(noReason.event(runId: run, at: 5) == nil)
        let context = AdvisorStep(
            domain: .context, suggestionId: .passedWarnMark, result: .shown, model: "sonnet")
        #expect(context.event(runId: run, at: 5) == nil)
    }

    @Test func modelAtStartIsTheDaemonsOnly() {
        #expect(SuggestionID.modelAtStart.isDaemonAct)
        #expect(SuggestionID.modelAtStart.domain == .model)
    }
}
