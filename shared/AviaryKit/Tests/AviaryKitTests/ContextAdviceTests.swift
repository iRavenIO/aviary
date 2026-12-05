import Foundation
import Testing

@testable import AviaryKit

/// The rules of the context advice (plan `context-plan.md` section 6): each row at, below and
/// above its mark, the request classes, and `auto.context` off.
@Suite struct ContextAdviceTests {
    private let run = RunID(generator: ULIDGenerator())

    /// Builds the events in order; ids from 1.
    private final class Trace {
        let run: RunID
        var events: [Event] = []
        init(_ run: RunID) { self.run = run }

        func user(side: Bool = false) {
            var attrs: [String: RecordJSON] = [:]
            if side { attrs[TraceKeys.side] = .int(1) }
            events.append(
                Event(
                    runId: run, id: events.count + 1, ts: Int64(events.count), kind: .user,
                    source: .hostGateway, trust: .agent, summary: "p", status: .ok,
                    attrs: .object(attrs)))
        }

        /// A request: `fixed` and `results` bytes of a request of `total` bytes, when given.
        func request(
            tokens: Int64? = nil, cls: String? = nil, fixed: Int64? = nil,
            results: Int64? = nil, total: Int64 = 100, input: Int64 = 0, cacheRead: Int64 = 0,
            window: Int64? = nil
        ) {
            var attrs: [String: RecordJSON] = [
                TraceKeys.inputTokens: .int(input), TraceKeys.cacheReadTokens: .int(cacheRead),
            ]
            if let tokens { attrs[TraceKeys.contextTokens] = .int(tokens) }
            if let cls { attrs[TraceKeys.requestClass] = .string(cls) }
            if let window { attrs[TraceKeys.contextWindow] = .int(window) }
            if fixed != nil || results != nil {
                let f = fixed ?? 0
                let r = results ?? 0
                attrs[TraceKeys.systemPromptBytes] = .int(f)
                attrs[TraceKeys.toolDefsBytes] = .int(0)
                attrs[TraceKeys.mcpToolDefsBytes] = .int(0)
                attrs[TraceKeys.toolResultsBytes] = .int(r)
                attrs[TraceKeys.userTextBytes] = .int(total - f - r)
                attrs[TraceKeys.agentTextBytes] = .int(0)
                attrs[TraceKeys.toolCallsBytes] = .int(0)
                attrs[TraceKeys.remindersBytes] = .int(0)
                attrs[TraceKeys.otherBytes] = .int(0)
            }
            events.append(
                Event(
                    runId: run, id: events.count + 1, ts: Int64(events.count), kind: .context,
                    source: .hostGateway, trust: .agent, summary: "", status: .ok,
                    attrs: .object(attrs)))
        }
    }

    private func ids(
        _ trace: Trace, _ settings: ContextAdviceSettings = ContextAdviceSettings(level: .suggest)
    ) -> [SuggestionID] {
        ContextAdvice.suggestions(events: trace.events, settings: settings).map(\.id)
    }

    private func find(
        _ id: SuggestionID, _ trace: Trace,
        _ settings: ContextAdviceSettings = ContextAdviceSettings(level: .suggest)
    ) -> ContextSuggestion? {
        ContextAdvice.suggestions(events: trace.events, settings: settings).first { $0.id == id }
    }

    // MARK: Row 1: fixed overhead above 40% for 5 requests

    @Test func fixedOverheadAtBelowAndAboveTheMark() {
        for (fixed, expected) in [(41 as Int64, true), (40, false), (39, false)] {
            let trace = Trace(run)
            for _ in 0..<5 { trace.request(fixed: fixed) }
            #expect(ids(trace).contains(.fixedOverhead) == expected, "fixed \(fixed)")
        }
        let four = Trace(run)
        for _ in 0..<4 { four.request(fixed: 90) }
        #expect(!ids(four).contains(.fixedOverhead))
        let suggestion = {
            let t = Trace(run)
            for _ in 0..<5 { t.request(fixed: 45) }
            return find(.fixedOverhead, t)
        }()
        #expect(suggestion?.signal(.fixedPercent) == 45)
        #expect(suggestion?.action == nil)
    }

    @Test func fixedOverheadCountsRequestsOfEveryClass() {
        let trace = Trace(run)
        for _ in 0..<5 { trace.request(cls: "subagent", fixed: 60) }
        #expect(ids(trace).contains(.fixedOverhead))
    }

    // MARK: Row 2: compacted 2 or more times within 20 turns

    private func compactions(turnsBetween: Int, cls: String? = "compaction") -> Trace {
        let trace = Trace(run)
        trace.user()
        trace.request(tokens: 150_000)
        trace.request(tokens: 20_000, cls: cls)
        for _ in 0..<turnsBetween { trace.user() }
        trace.request(tokens: 150_000)
        trace.request(tokens: 20_000, cls: cls)
        return trace
    }

    @Test func compactsOftenAtBelowAndAboveTheSpan() {
        #expect(ids(compactions(turnsBetween: 20)).contains(.compactsOften))
        #expect(ids(compactions(turnsBetween: 19)).contains(.compactsOften))
        #expect(!ids(compactions(turnsBetween: 21)).contains(.compactsOften))
        let once = Trace(run)
        once.request(tokens: 150_000)
        once.request(tokens: 20_000, cls: "compaction")
        #expect(!ids(once).contains(.compactsOften))
    }

    /// Without a class the drop of a main request's context to under half counts.
    @Test func compactsOftenSeesADropWithoutAClass() {
        #expect(ids(compactions(turnsBetween: 3, cls: nil)).contains(.compactsOften))
    }

    @Test func compactsOftenOffersTwiceTheSizeCappedAtTheRange() {
        let trace = compactions(turnsBetween: 2)
        var settings = ContextAdviceSettings(
            compactAt: 200_000, level: .suggest, sizeRange: 100_000...1_000_000)
        #expect(find(.compactsOften, trace, settings)?.action == .setContextSize(400_000))
        settings.compactAt = 600_000
        #expect(find(.compactsOften, trace, settings)?.action == .setContextSize(1_000_000))
        settings.compactAt = 1_000_000
        #expect(find(.compactsOften, trace, settings)?.action == nil)
        settings.compactAt = 200_000
        settings.sizeRange = nil
        #expect(find(.compactsOften, trace, settings)?.action == nil)
    }

    // MARK: The apply candidate (ruling B1 of context-stage4-plan.md)

    @Test func theApplyCandidateIsTheFirstSizeInsideTheRange() throws {
        let trace = compactions(turnsBetween: 2)
        let settings = ContextAdviceSettings(
            compactAt: 200_000, level: .suggest, sizeRange: 100_000...1_000_000)
        let found = try #require(
            ContextAdvice.applyCandidate(events: trace.events, settings: settings))
        #expect(found.suggestion.id == .compactsOften)
        #expect(found.tokens == 400_000)
        #expect(found.suggestion.action == .setContextSize(400_000))
    }

    /// Security negative test: no range (no size control), level off, or no suggestion that
    /// sets a size gives nothing to apply.
    @Test func noApplyCandidateWithoutARangeOrASize() {
        let trace = compactions(turnsBetween: 2)
        var settings = ContextAdviceSettings(
            compactAt: 200_000, level: .apply, sizeRange: nil)
        #expect(ContextAdvice.applyCandidate(events: trace.events, settings: settings) == nil)
        settings.sizeRange = 100_000...1_000_000
        settings.level = .off
        #expect(ContextAdvice.applyCandidate(events: trace.events, settings: settings) == nil)
        // Only a compact suggestion: nothing sets a size.
        let tools = Trace(run)
        tools.request(results: 80)
        settings.level = .suggest
        #expect(ContextAdvice.suggestions(events: tools.events, settings: settings).count == 1)
        #expect(ContextAdvice.applyCandidate(events: tools.events, settings: settings) == nil)
        // The compaction size at the top of the range: the rule offers no bigger size.
        settings.compactAt = 1_000_000
        #expect(ContextAdvice.applyCandidate(events: trace.events, settings: settings) == nil)
    }

    // MARK: Row 3: the peak stayed under 40% of the compaction size over a whole run

    @Test func neverNearLimitAtBelowAndAboveTheMark() {
        let ended = ContextAdviceSettings(compactAt: 100_000, level: .suggest, runEnded: true)
        for (peak, expected) in [(39_999 as Int64, true), (40_000, false), (40_001, false)] {
            let trace = Trace(run)
            trace.request(tokens: peak)
            #expect(ids(trace, ended).contains(.neverNearLimit) == expected, "peak \(peak)")
        }
        let trace = Trace(run)
        trace.request(tokens: 10_000)
        var running = ended
        running.runEnded = false
        #expect(!ids(trace, running).contains(.neverNearLimit))
    }

    @Test func neverNearLimitCountsTheRequestsOfEveryClass() {
        let trace = Trace(run)
        trace.request(tokens: 10_000)
        trace.request(tokens: 90_000, cls: "subagent")
        let ended = ContextAdviceSettings(compactAt: 100_000, level: .suggest, runEnded: true)
        #expect(!ids(trace, ended).contains(.neverNearLimit))
    }

    // MARK: Row 4: tool results above 50% of the request

    @Test func toolOutputFillsAtBelowAndAboveTheMark() {
        for (results, expected) in [(51 as Int64, true), (50, false), (49, false)] {
            let trace = Trace(run)
            trace.request(results: results)
            #expect(ids(trace).contains(.toolOutputFills) == expected, "results \(results)")
        }
        let trace = Trace(run)
        trace.request(results: 70)
        #expect(find(.toolOutputFills, trace)?.action == .compactNow)
    }

    @Test func toolOutputFillsReadsTheNewestRequestOfAnyClass() {
        let trace = Trace(run)
        trace.request(results: 10)
        trace.request(cls: "subagent", results: 80)
        #expect(ids(trace).contains(.toolOutputFills))
    }

    // MARK: Row 5: cache reads under 20% after the tenth request

    @Test func lowCacheReuseAtBelowAndAboveTheMark() {
        for (read, expected) in [(19 as Int64, true), (20, false), (21, false)] {
            let trace = Trace(run)
            for _ in 0..<10 { trace.request(input: 100 - read, cacheRead: read) }
            #expect(ids(trace).contains(.lowCacheReuse) == expected, "read \(read)")
        }
        let nine = Trace(run)
        for _ in 0..<9 { nine.request(input: 100, cacheRead: 0) }
        #expect(!ids(nine).contains(.lowCacheReuse))
    }

    // MARK: Row 6: the context passed the warn mark

    @Test func passedWarnMarkAtBelowAndAboveTheMark() {
        let settings = ContextAdviceSettings(compactAt: 100_000, warnAt: 70, level: .suggest)
        for (tokens, expected) in [(70_000 as Int64, true), (69_999, false), (70_001, true)] {
            let trace = Trace(run)
            trace.request(tokens: tokens)
            #expect(ids(trace, settings).contains(.passedWarnMark) == expected, "\(tokens)")
        }
    }

    /// The mark looks at every request; the percent shown is the newest main request's.
    @Test func passedWarnMarkCannotBeHiddenByAClass() {
        let settings = ContextAdviceSettings(compactAt: 100_000, warnAt: 70, level: .suggest)
        let trace = Trace(run)
        trace.request(tokens: 30_000, cls: "main")
        trace.request(tokens: 85_000, cls: "subagent")
        let suggestion = find(.passedWarnMark, trace, settings)
        #expect(suggestion != nil)
        #expect(suggestion?.signal(.usedTokens) == 30_000)
        #expect(suggestion?.action == .compactNow)
    }

    /// Review M2, negative: a newest request the agent names `compaction`, at 95%, still
    /// passes the mark; so do many such names before it.
    @Test func aCompactionClassDoesNotHideTheMark() {
        let settings = ContextAdviceSettings(compactAt: 100_000, warnAt: 70, level: .suggest)
        let newest = Trace(run)
        newest.request(tokens: 50_000)
        newest.request(tokens: 95_000, cls: "compaction")
        #expect(ids(newest, settings).contains(.passedWarnMark))
        let many = Trace(run)
        many.request(tokens: 95_000)
        for _ in 0..<5 { many.request(tokens: 95_000, cls: "compaction") }
        #expect(ids(many, settings).contains(.passedWarnMark))
    }

    /// A real drop of the tokens resets the mark; a dip that grows back does not.
    @Test func onlyAHeldDropResetsTheMark() {
        let settings = ContextAdviceSettings(compactAt: 100_000, warnAt: 70, level: .suggest)
        let held = Trace(run)
        held.request(tokens: 90_000)
        held.request(tokens: 10_000)
        held.request(tokens: 30_000)
        #expect(!ids(held, settings).contains(.passedWarnMark))
        let dip = Trace(run)
        dip.request(tokens: 90_000)
        dip.request(tokens: 1_000, cls: "auxiliary")
        dip.request(tokens: 60_000)
        #expect(ids(dip, settings).contains(.passedWarnMark))
    }

    /// Review M1, negative: 200,000 requests at the clamp, with values past it, do not trap.
    @Test func hugeNumbersDoNotTrap() {
        let huge: Int64 = 1 << 50
        var events: [Event] = []
        events.reserveCapacity(200_000)
        let attrs: RecordJSON = .object([
            TraceKeys.inputTokens: .int(huge), TraceKeys.cacheReadTokens: .int(huge),
            TraceKeys.cacheWriteTokens: .int(huge), TraceKeys.contextTokens: .int(huge),
        ])
        for index in 1...200_000 {
            events.append(
                Event(
                    runId: run, id: index, ts: Int64(index), kind: .context,
                    source: .hostGateway, trust: .agent, summary: "", status: .ok, attrs: attrs))
        }
        let settings = ContextAdviceSettings(compactAt: 100_000, level: .suggest, runEnded: true)
        let found = ContextAdvice.suggestions(events: events, settings: settings)
        #expect(found.contains { $0.id == .passedWarnMark })
        #expect(ContextAdvice.peakTokens(events: events) == 1 << 40)
        #expect(ContextAdvice.saturatingSum(.max, 1) == .max)
    }

    @Test func passedWarnMarkStartsAgainAfterACompaction() {
        let settings = ContextAdviceSettings(compactAt: 100_000, warnAt: 70, level: .suggest)
        let trace = Trace(run)
        trace.request(tokens: 90_000)
        trace.request(tokens: 10_000, cls: "compaction")
        trace.request(tokens: 20_000)
        #expect(!ids(trace, settings).contains(.passedWarnMark))
    }

    // MARK: Levels

    @Test func offGivesNothingAndApplyActsAsSuggest() {
        let trace = Trace(run)
        for _ in 0..<10 { trace.request(tokens: 95_000, fixed: 90, input: 100) }
        let on = ContextAdviceSettings(compactAt: 100_000, level: .suggest)
        #expect(!ids(trace, on).isEmpty)
        var off = on
        off.level = .off
        #expect(ContextAdvice.suggestions(events: trace.events, settings: off).isEmpty)
        var apply = on
        apply.level = .apply
        #expect(
            ContextAdvice.suggestions(events: trace.events, settings: apply)
                == ContextAdvice.suggestions(events: trace.events, settings: on))
    }

    @Test func outcomeNumbers() {
        let trace = compactions(turnsBetween: 2)
        #expect(ContextAdvice.compactionCount(events: trace.events) == 2)
        #expect(ContextAdvice.peakTokens(events: trace.events) == 150_000)
    }
}
