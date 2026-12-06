import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The Context tab's model (`ContextSeries`, CTX-APP-1): the meter follows the newest main
/// request, the marks look at every request, compactions are marked, and nothing overflows.
@Suite struct ContextSeriesTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func context(
        _ id: Int, tokens: Int64?, window: Int64? = 200_000, cls: String? = nil,
        side: Bool = false, extra: [String: RecordJSON] = [:]
    ) -> Event {
        var attrs = extra
        if let tokens { attrs[TraceKeys.contextTokens] = .int(tokens) }
        if let window { attrs[TraceKeys.contextWindow] = .int(window) }
        if let cls { attrs[TraceKeys.requestClass] = .string(cls) }
        if side { attrs[TraceKeys.side] = .int(1) }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .context,
            source: .hostGateway, trust: .host, summary: "s", status: .ok, attrs: .object(attrs))
    }

    private static func started(
        _ id: Int, compactAt: Int64?, size: String? = "auto", trust: Trust = .host
    ) -> Event {
        var attrs: [String: RecordJSON] = ["state": .string("running")]
        if let compactAt { attrs["compactAt"] = .int(compactAt) }
        if let size { attrs["contextSize"] = .string(size) }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .lifecycle,
            source: .hostVM, trust: trust, summary: "Run started", status: .ok,
            attrs: .object(attrs))
    }

    private static let sizes: [String: RecordJSON] = [
        TraceKeys.systemPromptBytes: .int(3_000), TraceKeys.toolDefsBytes: .int(2_000),
        TraceKeys.mcpToolDefsBytes: .int(1_000), TraceKeys.userTextBytes: .int(1_000),
        TraceKeys.agentTextBytes: .int(1_000), TraceKeys.toolCallsBytes: .int(500),
        TraceKeys.toolResultsBytes: .int(1_000), TraceKeys.remindersBytes: .int(500),
        TraceKeys.otherBytes: .int(0),
    ]

    // MARK: Class filtering

    @Test func subagentCompactionAndAuxiliaryDoNotMoveTheMeter() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 40_000, cls: "main"),
            Self.context(2, tokens: 150_000, cls: "subagent"),
            Self.context(3, tokens: 10_000, cls: "compaction"),
            Self.context(4, tokens: 5_000, cls: "auxiliary"),
            Self.context(5, tokens: 7_000, cls: "workflow"),
            Self.context(6, tokens: 9_000, side: true),
        ])
        #expect(series.newestMain?.id == 1)
        #expect(series.tokens == 40_000)
        #expect(series.mainPoints.map(\.id) == [1])
        #expect(series.subagentPoints.map(\.id) == [2, 5])
        #expect(series.requests.count == 6)
    }

    @Test func noClassCountsAsMain() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 1_000), Self.context(2, tokens: 2_000, cls: "subagent"),
            Self.context(3, tokens: 3_000),
        ])
        #expect(series.newestMain?.id == 3)
        #expect(series.mainPoints.count == 2)
    }

    @Test func eventsOutOfOrderAreSortedById() {
        let series = ContextSeries(events: [
            Self.context(3, tokens: 3_000), Self.context(1, tokens: 1_000),
        ])
        #expect(series.requests.map(\.id) == [1, 3])
        #expect(series.newestMain?.id == 3)
    }

    // MARK: Compactions

    @Test func aDropOfMoreThanHalfIsACompaction() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 100_000), Self.context(2, tokens: 50_000),
            Self.context(3, tokens: 120_000), Self.context(4, tokens: 59_999),
        ])
        // 100000 to 50000 is exactly half, not more: no mark. 120000 to 59999 is.
        #expect(series.compactions.map(\.id) == [4])
        #expect(series.compactions.first?.reason == .drop)
    }

    @Test func aSubagentBetweenTwoMainRequestsDoesNotMakeADrop() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 100_000), Self.context(2, tokens: 1_000, cls: "subagent"),
            Self.context(3, tokens: 90_000),
        ])
        #expect(series.compactions.isEmpty)
    }

    @Test func aCompactionRequestIsMarkedOnceWithItsDrop() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 180_000), Self.context(2, tokens: 20_000, cls: "compaction"),
            Self.context(3, tokens: 30_000),
        ])
        #expect(series.compactions.map(\.id) == [2])
        #expect(series.compactions.first?.reason == .compactionRequest)
        #expect(ContextTabText.summary(series).contains("compacted 1 time"))
    }

    // MARK: Marks over every class

    @Test func theMarksLookAtEveryClass() {
        let marks = ContextMarks(warnAt: 70, actAt: 90)
        let series = ContextSeries(
            events: [
                Self.context(1, tokens: 20_000, cls: "main"),
                Self.context(2, tokens: 185_000, cls: "subagent"),
                Self.context(3, tokens: 30_000, cls: "main"),
            ], marks: marks)
        #expect(series.passedWarn)
        #expect(series.passedAct)
        #expect(series.level == .normal)
    }

    @Test func aSideCallStillCountsForTheMarks() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 10_000), Self.context(2, tokens: 150_000, side: true),
        ])
        #expect(series.passedWarn)
        #expect(!series.passedAct)
    }

    @Test func theMarkIsReachedAtExactlyItsPercent() {
        let marks = ContextMarks(warnAt: 70, actAt: 90)
        let at = ContextSeries(events: [Self.context(1, tokens: 140_000)], marks: marks)
        #expect(at.passedWarn)
        #expect(at.level == .warn)
        let below = ContextSeries(events: [Self.context(1, tokens: 139_999)], marks: marks)
        #expect(!below.passedWarn)
        #expect(below.level == .normal)
    }

    @Test func marksComeFromTheSettingsRows() {
        let rows = [
            RunSettingRow(key: "run.context.warnAt", value: "50"),
            RunSettingRow(key: "run.context.actAt", value: "not a number"),
        ]
        let marks = ContextMarks(rows: rows)
        #expect(marks.warnAt == 50)
        #expect(marks.actAt == ContextMarks.defaultActAt)
        #expect(ContextMarks(rows: []).warnAt == ContextMarks.defaultWarnAt)
    }

    // MARK: The full mark

    @Test func theFullMarkIsCompactAtWhenTheRunHasOne() {
        let series = ContextSeries(events: [
            Self.started(1, compactAt: 100_000), Self.context(2, tokens: 50_000, window: 1_000_000),
        ])
        #expect(series.compactAt == 100_000)
        #expect(series.startSize == "auto")
        #expect(series.fullMark == 100_000)
        #expect(series.fraction == 0.5)
        #expect(series.markTokens(percent: 70) == 70_000)
    }

    @Test func theFullMarkIsTheWindowWithoutCompactAt() {
        let series = ContextSeries(events: [
            Self.started(1, compactAt: nil), Self.context(2, tokens: 50_000, window: 200_000),
        ])
        #expect(series.compactAt == nil)
        #expect(series.fullMark == 200_000)
        #expect(series.fraction == 0.25)
    }

    @Test func aStartRecordNotFromTheHostIsIgnored() {
        let series = ContextSeries(events: [
            Self.started(1, compactAt: 10_000, trust: .agent), Self.context(2, tokens: 50_000),
        ])
        #expect(series.compactAt == nil)
        #expect(series.fullMark == 200_000)
    }

    @Test func theFirstStartRecordCounts() {
        let series = ContextSeries(events: [
            Self.started(5, compactAt: 300_000), Self.started(1, compactAt: 100_000),
            Self.context(6, tokens: 1),
        ])
        #expect(series.compactAt == 100_000)
    }

    // MARK: Old events, empty, zero and huge values

    @Test func noEventsIsEmpty() {
        let series = ContextSeries(events: [])
        #expect(!series.hasEvents)
        #expect(series.newestMain == nil)
        #expect(series.fullMark == nil)
        #expect(series.fraction == nil)
        #expect(!series.passedWarn)
        #expect(series.parts == nil)
        #expect(series.chartTop == 1)
    }

    @Test func anEventWithoutSizesHasNoParts() {
        let series = ContextSeries(events: [Self.context(1, tokens: 1_000)])
        #expect(series.hasEvents)
        #expect(series.parts == nil)
    }

    @Test func anEventWithoutTokensOrWindowGivesNoFraction() {
        let series = ContextSeries(events: [Self.context(1, tokens: nil, window: nil)])
        #expect(series.fraction == nil)
        #expect(series.fullMark == nil)
        #expect(series.mainPoints.isEmpty)
        #expect(series.level == .normal)
    }

    @Test func zeroWindowAndZeroTokensDoNotDivideByZero() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 0, window: 0), Self.started(2, compactAt: 0),
        ])
        #expect(series.fullMark == nil)
        #expect(series.fraction == nil)
        #expect(!series.passedWarn)
        let zeroTokens = ContextSeries(events: [Self.context(1, tokens: 0)])
        #expect(zeroTokens.fraction == 0)
        #expect(zeroTokens.compactions.isEmpty)
    }

    @Test func hugeValuesDoNotOverflow() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: Int64.max, window: Int64.max),
            Self.context(2, tokens: Int64.max, window: 1),
            Self.context(
                3, tokens: Int64.max - 1, window: Int64.max,
                extra: [
                    TraceKeys.systemPromptBytes: .int(Int64.max), TraceKeys.toolDefsBytes: .int(1),
                    TraceKeys.mcpToolDefsBytes: .int(0), TraceKeys.userTextBytes: .int(0),
                    TraceKeys.agentTextBytes: .int(0), TraceKeys.toolCallsBytes: .int(0),
                    TraceKeys.toolResultsBytes: .int(0), TraceKeys.remindersBytes: .int(0),
                ]),
        ])
        #expect(series.passedAct)
        #expect(series.fraction != nil)
        #expect(series.chartTop == Int64.max)
        #expect(series.markTokens(percent: 99) != nil)
        // The sizes overflow when added, so there is no split.
        #expect(series.parts == nil)
        #expect(ContextSeries.reaches(Int64.max, percent: 100, of: Int64.max))
        #expect(!ContextSeries.reaches(Int64.max - 1, percent: 100, of: Int64.max))
    }

    @Test func negativeAndFractionalNumbersAreIgnored() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: nil, extra: [TraceKeys.contextTokens: .int(-5)]),
            Self.context(2, tokens: nil, extra: [TraceKeys.contextTokens: .double(1.5)]),
        ])
        #expect(series.mainPoints.isEmpty)
    }

    // MARK: Parts and the fixed overhead

    @Test func partsAndFixedOverhead() throws {
        let event = Self.context(
            1, tokens: 10_000,
            extra: Self.sizes.merging([TraceKeys.outputTokens: .int(0)]) { $1 })
        let parts = try #require(ContextSeries(events: [event]).parts)
        #expect(parts.rows.count == 9)
        // 3000 + 2000 + 1000 of 10000 bytes.
        #expect(parts.overhead.bytes == 6_000)
        #expect(parts.overhead.totalBytes == 10_000)
        #expect(parts.overhead.share == 0.6)
        #expect(parts.overhead.aboutTokens == 6_000)
        #expect(parts.rows.first { $0.kind == .systemPrompt }?.share == 0.3)
    }

    @Test func mcpServersSitUnderTheMcpRow() throws {
        var extra = Self.sizes
        extra[TraceKeys.mcpServers] = .array([
            .object(["server": .string("github"), "tools": .int(3), "bytes": .int(700)]),
            .object(["server": .string("other"), "tools": .int(1), "bytes": .int(300)]),
        ])
        let parts = try #require(
            ContextSeries(events: [Self.context(1, tokens: 10_000, extra: extra)]).parts)
        let mcp = try #require(parts.rows.first { $0.kind == .mcpTools })
        #expect(mcp.servers.map(\.name) == ["github", "other"])
        #expect(mcp.servers.first?.share == 0.07)
        #expect(parts.rows.filter { $0.kind != .mcpTools }.allSatisfy { $0.servers.isEmpty })
    }

    @Test func partsFollowTheNewestMainRequestNotASubagent() {
        let series = ContextSeries(events: [
            Self.context(1, tokens: 10_000, extra: Self.sizes),
            Self.context(2, tokens: 10_000, cls: "subagent"),
        ])
        #expect(series.parts != nil)
    }

    // MARK: Size

    @Test func tenThousandEventsMakeOneSeries() {
        var events: [Event] = []
        events.reserveCapacity(10_000)
        for i in 1...10_000 {
            let cls = i % 5 == 0 ? "subagent" : nil
            // Every 1000th main request drops to a tenth: a compaction.
            let tokens = Int64(i % 1_000 == 1 ? 1_000 : 1_000 + (i % 1_000) * 150)
            events.append(Self.context(i, tokens: tokens, cls: cls))
        }
        let series = ContextSeries(events: events)
        #expect(series.requests.count == 10_000)
        #expect(series.subagentPoints.count == 2_000)
        #expect(series.mainPoints.count == 8_000)
        #expect(series.compactions.count == 9)
        #expect(series.passedWarn)
        #expect(!series.passedAct)
    }

    // MARK: Settings rows

    @Test func contextSettingRowsCarryLimitsAndUnavailableChoices() {
        let size = ContextSettingRows.item(
            key: .contextSize,
            row: RunSettingRow(
                key: "run.context.size", value: "auto", level: .default, savable: true,
                projectValue: "400000",
                limits: RunSettingLimits(minimum: 100_000, maximum: 1_000_000, choices: ["auto"])),
            error: "refused as given")
        #expect(size.value == "Auto")
        #expect(size.control == .size(range: 100_000...1_000_000, current: "400000"))
        #expect(size.savedNext == RunSettingsText.savedNext("400K tokens"))
        #expect(size.error == "refused as given")
        #expect(size.limits == "A number from 100K to 1M tokens")

        let autoOnly = ContextSettingRows.item(
            key: .contextSize,
            row: RunSettingRow(
                key: "run.context.size", value: "auto", savable: true,
                limits: RunSettingLimits(choices: ["auto"])),
            error: nil)
        #expect(autoOnly.control == .size(range: nil, current: "auto"))
        #expect(autoOnly.note == "Not available for this agent")

        let atAct = ContextSettingRows.item(
            key: .contextAtAct,
            row: RunSettingRow(
                key: "run.context.atAct", value: "notify", savable: true,
                limits: RunSettingLimits(
                    choices: ["notify", "compact", "pause"], unavailable: ["compact", "pause"])),
            error: nil)
        guard case .choice(let options, let selection) = atAct.control else {
            Issue.record("not a choice")
            return
        }
        #expect(selection == "notify")
        #expect(options.map(\.available) == [true, false, false])
        #expect(atAct.note == "compact, pause: " + ContextTabText.unavailableReason)

        let warn = ContextSettingRows.item(
            key: .contextWarnAt,
            row: RunSettingRow(
                key: "run.context.warnAt", value: "70", savable: true,
                limits: RunSettingLimits(minimum: 50, maximum: 95)),
            error: nil)
        #expect(warn.value == "70%")
        #expect(warn.control == .percent(range: 50...95, current: 70))

        let notSavable = ContextSettingRows.item(
            key: .contextActAt, row: RunSettingRow(key: "run.context.actAt", value: "90"),
            error: nil)
        #expect(notSavable.control == .readOnly)
    }

    @Test func sizeDraftsAreAutoOrDigitsInRange() {
        let range = 100_000...1_000_000
        #expect(ContextSettingRows.sizeValue("auto", range: range) == "auto")
        #expect(ContextSettingRows.sizeValue(" AUTO ", range: range) == "auto")
        #expect(ContextSettingRows.sizeValue("400000", range: range) == "400000")
        #expect(ContextSettingRows.sizeValue("99999", range: range) == nil)
        #expect(ContextSettingRows.sizeValue("4e5", range: range) == nil)
        #expect(ContextSettingRows.sizeValue("-400000", range: range) == nil)
        #expect(ContextSettingRows.sizeValue("99999999999999999999", range: range) == nil)
        #expect(ContextSettingRows.sizeValue("400000", range: nil) == nil)
        #expect(ContextSettingRows.sizeValue("auto", range: nil) == "auto")
    }
}
