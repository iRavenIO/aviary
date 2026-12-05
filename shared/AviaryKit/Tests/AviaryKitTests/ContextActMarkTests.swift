import Foundation
import Testing

@testable import AviaryKit

/// The act mark (amendment C47): the rule of the warn mark with `actAt`, of any request class.
@Suite struct ContextActMarkTests {
    private let run = RunID(generator: ULIDGenerator())

    private func context(
        _ id: Int, tokens: Int64?, cls: String? = nil, side: Bool = false, window: Int64? = nil
    ) -> Event {
        var attrs: [String: RecordJSON] = [:]
        if let tokens { attrs[TraceKeys.contextTokens] = .int(tokens) }
        if let cls { attrs[TraceKeys.requestClass] = .string(cls) }
        if side { attrs[TraceKeys.side] = .int(1) }
        if let window { attrs[TraceKeys.contextWindow] = .int(window) }
        return Event(
            runId: run, id: id, ts: Int64(id), kind: .context, source: .hostGateway,
            trust: .agent, summary: "", status: .ok, attrs: .object(attrs))
    }

    private func settings(actAt: Int = 90, compactAt: Int? = 100_000) -> ContextAdviceSettings {
        ContextAdviceSettings(compactAt: compactAt, actAt: actAt)
    }

    @Test func atBelowAndAboveTheMark() {
        let below = [context(1, tokens: 89_999)]
        let at = [context(1, tokens: 90_000)]
        let above = [context(1, tokens: 95_000)]
        #expect(ContextAdvice.actMark(events: below, settings: settings()) == nil)
        let mark = ContextAdvice.actMark(events: at, settings: settings())
        #expect(
            mark
                == ContextActMark(
                    highestTokens: 90_000, markTokens: 100_000, actAt: 90, crossingStart: 0))
        #expect(ContextAdvice.actMark(events: above, settings: settings()) != nil)
    }

    @Test func withoutTheCompactionSizeTheWindowOfTheNewestRequestIsTheMark() {
        let events = [context(1, tokens: 180_000, window: 200_000)]
        #expect(ContextAdvice.actMark(events: events, settings: settings(compactAt: nil)) != nil)
        let low = [context(1, tokens: 170_000, window: 200_000)]
        #expect(ContextAdvice.actMark(events: low, settings: settings(compactAt: nil)) == nil)
        // Neither size nor window: nothing can be told.
        let none = [context(1, tokens: 999_999)]
        #expect(ContextAdvice.actMark(events: none, settings: settings(compactAt: nil)) == nil)
    }

    @Test func aCompactionResetsTheMarkAndStartsANewCrossing() {
        let before = [context(1, tokens: 95_000)]
        #expect(ContextAdvice.actMark(events: before, settings: settings())?.crossingStart == 0)
        // The main conversation dropped: below the mark again.
        let after = before + [context(2, tokens: 20_000), context(3, tokens: 40_000)]
        #expect(ContextAdvice.actMark(events: after, settings: settings()) == nil)
        // It grew back to the mark: a new crossing, named by the compaction's event.
        let again = after + [context(4, tokens: 91_000)]
        #expect(ContextAdvice.actMark(events: again, settings: settings())?.crossingStart == 2)
    }

    /// C44: the class is the agent's own word. A big request labelled `subagent`, `side` or
    /// any other class still passes the mark; a small one labelled so does not reset it; a
    /// request labelled `compaction` does not reset it.
    @Test func noLabelHoldsTheMarkBackOrResetsIt() {
        let labels: [(String?, Bool)] = [
            ("subagent", false), ("auxiliary", false), ("workflow", false), (nil, true),
            ("compaction", false),
        ]
        for (cls, side) in labels {
            let big = [
                context(1, tokens: 10_000), context(2, tokens: 95_000, cls: cls, side: side),
            ]
            #expect(ContextAdvice.actMark(events: big, settings: settings()) != nil)
            let small = [
                context(1, tokens: 95_000), context(2, tokens: 500, cls: cls, side: side),
                context(3, tokens: 95_500),
            ]
            #expect(ContextAdvice.actMark(events: small, settings: settings())?.crossingStart == 0)
        }
    }

    @Test func hugeNumbersDoNotTrap() {
        let events = [context(1, tokens: Int64.max, window: Int64.max)]
        let mark = ContextAdvice.actMark(
            events: events, settings: ContextAdviceSettings(compactAt: Int.max, actAt: 99))
        #expect(mark != nil)
        #expect(ContextAdvice.actMark(events: events, settings: settings(actAt: Int.max)) == nil)
        #expect(ContextAdvice.actMark(events: events, settings: settings(actAt: 0)) == nil)
        #expect(ContextAdvice.actMark(events: events, settings: settings(actAt: -5)) == nil)
    }

    @Test func noTokensNoMark() {
        #expect(ContextAdvice.actMark(events: [], settings: settings()) == nil)
        #expect(
            ContextAdvice.actMark(events: [context(1, tokens: nil)], settings: settings()) == nil)
    }
}
