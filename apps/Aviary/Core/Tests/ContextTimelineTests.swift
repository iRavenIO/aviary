import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The over-time view: the split of earlier turns and this turn, cache per request
/// and the turns list.
@Suite struct ContextTimelineTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func context(
        _ id: Int, tokens: Int64?, turn: Int? = nil, cls: String? = nil, read: Int64? = nil,
        write: Int64? = nil, input: Int64? = nil, sizes: Bool = false
    ) -> Event {
        var attrs: [String: RecordJSON] = [TraceKeys.contextWindow: .int(200_000)]
        if let tokens { attrs[TraceKeys.contextTokens] = .int(tokens) }
        if let turn { attrs[TraceKeys.turn] = .int(Int64(turn)) }
        if let cls { attrs[TraceKeys.requestClass] = .string(cls) }
        if let read { attrs[TraceKeys.cacheReadTokens] = .int(read) }
        if let write { attrs[TraceKeys.cacheWriteTokens] = .int(write) }
        if let input { attrs[TraceKeys.inputTokens] = .int(input) }
        if sizes {
            attrs[TraceKeys.systemPromptBytes] = .int(3_000)
            attrs[TraceKeys.toolDefsBytes] = .int(1_000)
            attrs[TraceKeys.mcpToolDefsBytes] = .int(0)
            attrs[TraceKeys.userTextBytes] = .int(1_000)
            attrs[TraceKeys.agentTextBytes] = .int(0)
            attrs[TraceKeys.toolCallsBytes] = .int(0)
            attrs[TraceKeys.toolResultsBytes] = .int(5_000)
            attrs[TraceKeys.remindersBytes] = .int(0)
            attrs[TraceKeys.otherBytes] = .int(0)
        }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .context,
            source: .hostGateway, trust: .host, summary: "s", status: .ok, attrs: .object(attrs))
    }

    private static func timeline(_ events: [Event]) -> ContextTimeline {
        ContextTimeline(series: ContextSeries(events: events))
    }

    @Test func earlierIsThePreviousTurnsLastRequestCappedAtTotal() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1),
            Self.context(2, tokens: 14_000, turn: 1),
            Self.context(3, tokens: 20_000, turn: 2),
            Self.context(4, tokens: 26_000, turn: 2),
            Self.context(5, tokens: 9_000, turn: 3),
        ])
        #expect(t.points.map(\.earlier) == [0, 0, 14_000, 14_000, 9_000])
        #expect(t.points.map(\.added) == [10_000, 14_000, 6_000, 12_000, 0])
        #expect(t.turnStarts.map(\.turn) == [1, 2, 3])
        #expect(t.turnStarts.map(\.ordinal) == [0, 2, 4])
    }

    @Test func noTurnsNamed() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000), Self.context(2, tokens: 12_000),
        ])
        #expect(t.points.allSatisfy { $0.earlier == nil && $0.added == nil })
        #expect(t.turnStarts.isEmpty)
        #expect(t.turns.count == 1)
        #expect(t.turns[0].turn == nil)
        #expect(t.turns[0].lines.first?.requests == 2)
        #expect(ContextTimelineText.title(t.turns[0]) == "Requests")
    }

    @Test func compactionInTheMiddleResetsTheEarlierPart() {
        let t = Self.timeline([
            Self.context(1, tokens: 100_000, turn: 1),
            Self.context(2, tokens: 150_000, turn: 2),
            Self.context(3, tokens: 30_000, turn: 2, cls: "compaction"),
            Self.context(4, tokens: 32_000, turn: 2),
            Self.context(5, tokens: 40_000, turn: 2),
            Self.context(6, tokens: 45_000, turn: 3),
        ])
        #expect(t.points.map(\.id) == [1, 2, 4, 5, 6])
        // The first request after the compaction is all compacted context.
        #expect(t.points[2].afterCompaction)
        #expect(t.points.map(\.earlier) == [0, 100_000, 32_000, 32_000, 40_000])
        #expect(t.compactionMarks == [1.5])
        let turn2 = t.turns.first { $0.turn == 2 }
        #expect(turn2?.lines.map(\.kind) == [.main, .compaction])
        #expect(turn2?.lines.first?.requests == 3)
    }

    @Test func aDropCompactionMarksBetweenThePoints() {
        let t = Self.timeline([
            Self.context(1, tokens: 100_000, turn: 1),
            Self.context(2, tokens: 20_000, turn: 1),
        ])
        #expect(t.compactionMarks == [0.5])
        #expect(t.points[1].earlier == 20_000)
    }

    @Test func aSubagentRequestBetweenMainRequestsStaysOutOfTheStack() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1, read: 5),
            Self.context(2, tokens: 90_000, turn: 1, cls: "subagent", read: 70_000, write: 1_000),
            Self.context(3, tokens: 12_000, turn: 1, read: 7),
        ])
        #expect(t.points.map(\.id) == [1, 3])
        let lines = t.turns[0].lines
        #expect(lines.map(\.kind) == [.main, .subagent])
        #expect(lines[0].cacheRead == 12)
        #expect(lines[0].tokens == 12_000)
        #expect(lines[1].tokens == 90_000)
        #expect(lines[1].cacheRead == 70_000)
        #expect(lines[1].cacheWrite == 1_000)
        #expect(lines[1].earlierShare == nil)
        #expect(ContextTimelineText.title(lines[1]) == "Subagent")
    }

    @Test func missingUsageStaysNil() {
        let t = Self.timeline([Self.context(1, tokens: 10_000, turn: 1)])
        let p = t.points[0]
        #expect(p.cacheRead == nil && p.cacheWrite == nil && p.input == nil)
        #expect(t.turns[0].lines[0].cacheRead == nil)
        #expect(ContextTimelineText.value(nil) == "–")
    }

    @Test func usageIsPerRequest() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1, read: 8_000, write: 1_000, input: 1_000)
        ])
        #expect(t.points[0].cacheRead == 8_000)
        #expect(t.points[0].cacheWrite == 1_000)
        #expect(t.points[0].input == 1_000)
    }

    @Test func partsAreBuiltForEveryRequestAndAddUp() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1, sizes: true),
            Self.context(2, tokens: 12_000, turn: 1, sizes: true),
        ])
        for point in t.points {
            #expect(point.bands.reduce(0) { $0 + $1.tokens } == point.tokens)
            #expect(!point.bands.contains { $0.band == .unsplit })
        }
        #expect(t.bands.first == .part(.systemPrompt))
    }

    @Test func theNewestAnswerIsTheRestOfTheStack() {
        var event = Self.context(1, tokens: 10_000, turn: 1, sizes: true)
        guard case .object(var attrs) = event.attrs else { return }
        attrs[TraceKeys.outputTokens] = .int(500)
        event = Event(
            runId: Self.runId, id: 1, ts: event.ts, kind: .context, source: .hostGateway,
            trust: .host, summary: "s", status: .ok, attrs: .object(attrs))
        let p = Self.timeline([event]).points[0]
        #expect(p.tokens(of: .part(.answer)) == 500)
        #expect(p.bands.reduce(0) { $0 + $1.tokens } == 10_000)
    }

    @Test func aRequestWithNoPartsMeasuredIsOneUnsplitBand() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1, sizes: true),
            Self.context(2, tokens: 12_000, turn: 1),
        ])
        #expect(t.points[1].bands == [ContextBandValue(band: .unsplit, tokens: 12_000)])
        #expect(t.points[1].tokens(of: .part(.systemPrompt)) == 0)
        #expect(t.bands.contains(.unsplit))
        #expect(t.bands.last == .unsplit)
    }

    @Test func turnsListIsNewestFirstAndRequestsWithoutTokensDrawNothing() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1),
            Self.context(2, tokens: nil, turn: 2),
            Self.context(3, tokens: 20_000, turn: 2),
        ])
        #expect(t.points.map(\.id) == [1, 3])
        #expect(t.turns.map(\.turn) == [2, 1])
        #expect(t.turns[0].lines[0].requests == 2)
        #expect(t.turns[0].lines[0].earlierShare == 0.5)
    }

    @Test func emptySeries() {
        let t = Self.timeline([])
        #expect(t.points.isEmpty && t.turns.isEmpty && t.compactionMarks.isEmpty)
        #expect(t.top == 1)
    }

    @Test func aTurnNumberThatComesBackKeepsRowIdsApart() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1),
            Self.context(2, tokens: 12_000, turn: 2),
            Self.context(3, tokens: 9_000, turn: 1, cls: "subagent"),
            Self.context(4, tokens: 14_000, turn: 2),
        ])
        let ids = t.turns.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(t.turns.count == 4)
    }

    @Test func theBandRowsAreBuiltOnceForEveryPointAndBand() {
        let t = Self.timeline([
            Self.context(1, tokens: 10_000, turn: 1, sizes: true),
            Self.context(2, tokens: 12_000, turn: 1),
        ])
        #expect(t.bandRows.count == t.points.count * t.bands.count)
        #expect(Set(t.bandRows.map(\.id)).count == t.bandRows.count)
    }
}
