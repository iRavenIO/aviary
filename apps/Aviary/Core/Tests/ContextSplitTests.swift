import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The context split of ruling H5: sizes in bytes from the newest main-thread `context` event,
/// shown as estimated shares of the reported context tokens.
@Suite struct ContextSplitTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(_ id: Int, _ attrs: [String: RecordJSON]) -> Event {
        Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .context,
            source: .hostGateway, trust: .host, summary: "s", status: .ok, attrs: .object(attrs))
    }

    private static let sizeKeys = [
        TraceKeys.systemPromptBytes, TraceKeys.toolDefsBytes, TraceKeys.mcpToolDefsBytes,
        TraceKeys.userTextBytes, TraceKeys.agentTextBytes, TraceKeys.toolCallsBytes,
        TraceKeys.toolResultsBytes, TraceKeys.remindersBytes, TraceKeys.otherBytes,
    ]

    /// The sizes in the order of `sizeKeys`; eight values give an event of before `otherBytes`.
    private static func sized(
        _ bytes: [Int64], tokens: Int64 = 10_000, output: Int64 = 0, window: Int64 = 100_000
    ) -> [String: RecordJSON] {
        var attrs: [String: RecordJSON] = [
            TraceKeys.contextWindow: .int(window), TraceKeys.contextTokens: .int(tokens),
            TraceKeys.outputTokens: .int(output),
        ]
        for (key, value) in zip(sizeKeys, bytes) { attrs[key] = .int(value) }
        return attrs
    }

    private static func sum(_ rows: [ContextShare]) -> Int64 { rows.reduce(0) { $0 + $1.tokens } }

    @Test func splitIsSharesOfTheRequestTokens() {
        // system 1000, user 1000, agent 2000, results 4000, other 2000
        let use = SessionUse(events: [
            Self.event(
                1,
                Self.sized(
                    [1000, 0, 0, 1000, 2000, 0, 4000, 0, 2000], tokens: 11_000, output: 1_000))
        ])
        #expect(use.contextParts.count == 9)
        let split = use.contextSplit
        #expect(
            split.map(\.kind) == [
                .systemPrompt, .userText, .agentText, .toolResults, .other, .answer,
            ])
        #expect(split.map(\.tokens) == [1_000, 1_000, 2_000, 4_000, 2_000, 1_000])
        #expect(Self.sum(split) == 11_000)
        #expect(split[3].fraction == 0.04)
        #expect(use.contextFree?.tokens == 89_000)
        #expect(split.map(\.label).contains("Images and other"))
    }

    /// Events recorded before `otherBytes` still give a split from the eight older sizes.
    @Test func eightSizesStillGiveASplit() {
        let use = SessionUse(events: [
            Self.event(1, Self.sized([1, 0, 0, 1, 0, 0, 0, 0], tokens: 10))
        ])
        #expect(use.contextParts.count == 8)
        #expect(use.contextSplit.map(\.tokens) == [5, 5])
    }

    /// Largest remainder: three equal parts of 100 tokens give 34, 33, 33, not 99.
    @Test func rowsAddUpToTheReportedTokens() {
        let thirds = SessionUse(events: [
            Self.event(1, Self.sized([1, 0, 0, 1, 1, 0, 0, 0, 0], tokens: 100))
        ])
        #expect(thirds.contextSplit.map(\.tokens) == [34, 33, 33])
        #expect(Self.sum(thirds.contextSplit) == 100)
        let odd = SessionUse(events: [
            Self.event(
                1, Self.sized([7, 3, 11, 13, 17, 19, 23, 29, 31], tokens: 99_991, output: 7))
        ])
        #expect(Self.sum(odd.contextSplit) == 99_991)
        // A part too small for one token is left out, not shown as 0.
        let small = SessionUse(events: [
            Self.event(1, Self.sized([1, 0, 0, 1_000_000, 0, 0, 0, 0, 0], tokens: 100))
        ])
        #expect(small.contextSplit.map(\.kind) == [.userText])
        #expect(Self.sum(small.contextSplit) == 100)
    }

    /// Tokens above the window: the rows never add up to more than the bar, free space is 0.
    @Test func tokensOverTheWindowAreClamped() {
        let use = SessionUse(events: [
            Self.event(
                1, Self.sized([1, 0, 0, 1, 1, 0, 0, 0, 0], tokens: 300_000, window: 200_000))
        ])
        let split = use.contextSplit
        #expect(split.count == 3)
        #expect(split.reduce(0) { $0 + $1.fraction } <= 1.000_000_1)
        #expect(Self.sum(split) == 300_000)
        #expect(use.contextFree?.tokens == 0 && use.contextFree?.fraction == 0)
    }

    /// Whole numbers sent as doubles are read as counts.
    @Test func wholeDoublesAreCounts() {
        var attrs = Self.sized([0, 0, 0, 0, 0, 0, 0, 0, 0], tokens: 10)
        attrs[TraceKeys.userTextBytes] = .double(12)
        let use = SessionUse(events: [Self.event(1, attrs)])
        #expect(use.contextSplit.map(\.kind) == [.userText])
        #expect(use.contextSplit.first?.tokens == 10)
    }

    @Test func olderEventsHaveNoSplit() {
        let use = SessionUse(events: [
            Self.event(1, [TraceKeys.contextWindow: .int(100), TraceKeys.contextTokens: .int(5)])
        ])
        #expect(use.contextParts.isEmpty && use.contextSplit.isEmpty && use.contextFree == nil)
        #expect(use.estimatedTokens().isEmpty)
        #expect(use.contextFraction == 0.05)
    }

    // Security: a split with a missing, negative or wrongly typed size is not shown at all,
    // never in part.
    @Test func partialOrBadSplitIsDropped() {
        let ones: [Int64] = [1, 1, 1, 1, 1, 1, 1, 1, 1]
        var missing = Self.sized(ones)
        missing[TraceKeys.remindersBytes] = nil
        var negative = Self.sized(ones)
        negative[TraceKeys.userTextBytes] = .int(-5)
        var text = Self.sized(ones)
        text[TraceKeys.toolCallsBytes] = .string("12")
        var fraction = Self.sized(ones)
        fraction[TraceKeys.agentTextBytes] = .double(1.5)
        var badOther = Self.sized(ones)
        badOther[TraceKeys.otherBytes] = .string("x")
        var negativeOther = Self.sized(ones)
        negativeOther[TraceKeys.otherBytes] = .int(-1)
        for attrs in [missing, negative, text, fraction, badOther, negativeOther] {
            let use = SessionUse(events: [Self.event(1, attrs)])
            #expect(use.contextParts.isEmpty)
            #expect(use.contextSplit.isEmpty)
        }
        let zero = SessionUse(events: [Self.event(1, Self.sized([0, 0, 0, 0, 0, 0, 0, 0, 0]))])
        #expect(zero.contextSplit.isEmpty && zero.contextFree == nil)
    }

    // Security: sizes and tokens at the integer limit neither trap nor give more tokens than
    // were reported; sizes whose sum overflows give no split.
    @Test func hugeNumbersStayBounded() {
        let max = Int64.max
        let overflow = SessionUse(events: [
            Self.event(1, Self.sized(Array(repeating: max, count: 9), tokens: max, window: max))
        ])
        #expect(overflow.contextSplit.isEmpty && overflow.estimatedTokens().isEmpty)
        let one = SessionUse(events: [
            Self.event(1, Self.sized([max, 0, 0, 0, 0, 0, 0, 0, 0], tokens: max, window: max))
        ])
        #expect(one.contextSplit.map(\.tokens) == [max])
        let split = SessionUse(events: [
            Self.event(
                1, Self.sized([max / 2, max / 2, 0, 0, 0, 0, 0, 0, 1], tokens: max, window: 1))
        ])
        #expect(Self.sum(split.contextSplit) == max)
        #expect(split.contextSplit.reduce(0) { $0 + $1.fraction } <= 1.000_000_1)
        let over = SessionUse(events: [
            Self.event(1, Self.sized([1, 0, 0, 0, 0, 0, 0, 0, 0], tokens: 50, output: 900))
        ])
        #expect(over.estimatedTokens().allSatisfy { $0.tokens == 0 })
        let tiny = SessionUse(events: [
            Self.event(1, Self.sized([1, 0, 0, 0, 0, 0, 0, 0, 0], tokens: 50, window: 10))
        ])
        #expect(tiny.contextFree?.tokens == 0)
        #expect(tiny.contextSplit.allSatisfy { $0.fraction <= 1 })
    }

    @Test func sideCallsDoNotReplaceTheSplit() {
        var side = Self.sized([5, 0, 0, 5, 0, 0, 0, 0, 0])
        side[TraceKeys.side] = .int(1)
        let use = SessionUse(events: [
            Self.event(1, Self.sized([0, 0, 0, 0, 0, 0, 7, 0, 0])),
            Self.event(2, side),
        ])
        #expect(use.contextSplit.first?.kind == .toolResults)
    }
}
