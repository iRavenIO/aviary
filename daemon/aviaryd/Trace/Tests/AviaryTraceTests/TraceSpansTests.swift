import AviaryKit
import Foundation
import Testing

@testable import AviaryTrace

@Suite struct TraceSpansTests {
    private static let secret = "PRIVATE-text"
    private let id = RunID(rawValue: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV")!

    private func event(
        _ number: Int, _ kind: EventKind, _ attrs: [String: RecordJSON] = [:], tool: String? = nil,
        status: EventStatus = .ok, at: Int64 = 1_000_000_000
    ) -> Event {
        Event(
            runId: id, id: number, ts: at, kind: kind, source: .hostGateway, trust: .host,
            toolUseId: tool, summary: Self.secret, status: status, attrs: .object(attrs))
    }

    private func make(_ level: TraceLevel, gateway: Bool = false) -> TraceSpans {
        TraceSpans(
            run: TraceRun(id: id, agentId: "codex", version: "1.0.0", throughGateway: gateway),
            level: level)
    }

    private func sent(_ maker: TraceSpans, _ events: [Event]) throws -> String {
        var calls: [String: Event] = [:]
        let batch = SpanBatch(run: maker.run, spans: maker.spans(events, calls: &calls))
        return String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)
    }

    /// Every field of every kind holds the text here. None of it may be in what is sent.
    @Test func factsHaveNoTextOfTheRun() throws {
        let keys = [
            TraceKeys.model, TraceKeys.tool, TraceKeys.input, TraceKeys.note, TraceKeys.costUsd,
            TraceKeys.stopReason, TraceKeys.thread, TraceKeys.part, TraceKeys.inputTokens,
        ]
        let bad = "\(Self.secret) in /p/shop/file.ts"
        let all = Dictionary(uniqueKeysWithValues: keys.map { ($0, RecordJSON.string(bad)) })
        var events = EventKind.allCases.enumerated().map { event($0.offset + 1, $0.element, all) }
        for phase in [TraceKeys.phaseCall, TraceKeys.phaseResult] {
            events.append(
                event(
                    events.count + 1, .tool, all.merging([TraceKeys.phase: .string(phase)]) { $1 },
                    tool: bad))
        }
        let text = try sent(make(.facts), events)
        #expect(!text.contains("PRIVATE") && !text.contains("shop") && !text.contains("file.ts"))
        #expect(text.contains("execute_tool") && text.contains("\"unknown\""))
        #expect(try sent(make(.content), events).contains("PRIVATE"))
        #expect(!(try sent(make(.off), events)).contains("spanId"))
    }

    @Test func aModelCallHasItsNumbers() throws {
        var calls: [String: Event] = [:]
        let span = try #require(
            make(.facts).spans(
                [
                    event(
                        1, .context,
                        [
                            "model": .string("gpt-5"), "inputTokens": .int(10),
                            "outputTokens": .int(3),
                            "cacheReadTokens": .int(100), "cacheWriteTokens": .int(5),
                            "durationMs": .int(1500), "costUsd": .string("0.0123"),
                        ])
                ], calls: &calls
            ).first)
        #expect(span.from == 998_500_000 && span.to == 1_000_000_000)
        #expect(span.attributes.contains(.count("gen_ai.usage.input_tokens", 115)))
        #expect(span.attributes.contains(.count("gen_ai.usage.cache_read.input_tokens", 100)))
        #expect(span.attributes.contains(.text("gen_ai.request.model", "gpt-5")))
        #expect(!span.attributes.contains { $0.key == "aviary.reported_by" })
    }

    @Test func numbersThatCannotBeAreLeftOut() {
        var calls: [String: Event] = [:]
        let spans = make(.facts).spans(
            [
                event(
                    1, .context,
                    [
                        "inputTokens": .int(.max), "cacheReadTokens": .int(1),
                        "outputTokens": .int(-4),
                        "durationMs": .int(.max), "costUsd": .string("1e9"),
                    ])
            ], calls: &calls)
        #expect(spans[0].from == spans[0].to)
        #expect(
            spans[0].attributes.map(\.key) == [
                "gen_ai.operation.name", "session.id", "gen_ai.usage.cache_read.input_tokens",
            ])
    }

    @Test func aCallAndItsResultAreOneSpanAlsoInTwoParts() {
        var calls: [String: Event] = [:]
        let call = event(
            1, .tool, ["phase": .string("call"), "tool": .string("Bash")], tool: "t1", at: 5_000_000
        )
        let result = event(
            2, .tool, ["phase": .string("result")], tool: "t1", status: .error, at: 9_000_000)
        #expect(make(.facts).spans([call], calls: &calls).isEmpty && calls.count == 1)
        let spans = make(.facts).spans([result], calls: &calls)
        #expect(spans.count == 1 && calls.isEmpty)
        #expect(spans[0].from == 5_000_000 && spans[0].to == 9_000_000 && spans[0].failed)
        #expect(spans[0].attributes.contains(.text("gen_ai.tool.name", "Bash")))
    }

    @Test func factsDoNotNameTheServerOfATool() throws {
        let events = ["call", "result"].enumerated().map {
            event(
                $0.offset + 1, .tool,
                ["phase": .string($0.element), "tool": .string("mcp__customer-db__read")], tool: "t"
            )
        }
        #expect(!(try sent(make(.facts), events)).contains("customer"))
        #expect(try sent(make(.content), events).contains("customer-db"))
    }

    @Test func theSameStepIsTheSameSpan() {
        var calls: [String: Event] = [:]
        let one = make(.facts).spans([event(1, .user), event(2, .user)], calls: &calls)
        let again = make(.facts).spans([event(1, .user)], calls: &calls)
        #expect(one[0] == again[0] && one[0].spanId != one[1].spanId)
        #expect(one[0].traceId.count == 32 && one[0].spanId.count == 16)
        let whole = make(.facts).whole(from: 1, to: 2, failed: false)
        #expect(one[0].parentSpanId == whole.spanId && whole.parentSpanId == nil)
    }

    @Test func aCallThroughAGatewayIsMarked() throws {
        #expect(
            try sent(make(.facts, gateway: true), [event(1, .context)]).contains(
                "aviary.reported_by"))
    }

    @Test func theFormIsThatOfOTLP() throws {
        let data = Data(
            try sent(make(.facts), [event(1, .context, ["outputTokens": .int(3)])]).utf8)
        let all = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let resource = try #require((all["resourceSpans"] as? [[String: Any]])?.first)
        let span = try #require(
            ((resource["scopeSpans"] as? [[String: Any]])?.first?["spans"] as? [[String: Any]])?
                .first)
        #expect(span["startTimeUnixNano"] as? String == "1000000000000")
        let last = try #require((span["attributes"] as? [[String: Any]])?.last)
        #expect((last["value"] as? [String: String]) == ["intValue": "3"])
    }
}
