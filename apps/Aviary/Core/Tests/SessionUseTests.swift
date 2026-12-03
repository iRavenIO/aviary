import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct SessionUseTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(
        _ id: Int, _ kind: EventKind, _ attrs: [String: RecordJSON]? = nil
    ) -> Event {
        Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: kind,
            source: .hostGateway, trust: .host, summary: "s", status: .ok,
            attrs: attrs.map { .object($0) })
    }

    @Test func emptyEvents() {
        let use = SessionUse(events: [])
        #expect(!use.hasAgentNumbers)
        #expect(use.contextFraction == nil)
        #expect(use.requests == 0 && use.blocked == 0)
        #expect(use.agentLines.isEmpty)
    }

    @Test func hostOnly() {
        let use = SessionUse(events: [
            Self.event(1, .lifecycle),
            Self.event(2, .net, ["bytesUp": .int(100), "bytesDown": .int(1_200_000)]),
            Self.event(3, .net, ["bytesUp": .int(50)]),
            Self.event(4, .blocked, ["bytesUp": .int(0)]),
            Self.event(5, .dns),
        ])
        #expect(use.requests == 2)
        #expect(use.blocked == 1)
        #expect(use.bytesSent == 150)
        #expect(use.bytesReceived == 1_200_000)
        #expect(!use.hasAgentNumbers)
    }

    @Test func contextNewestWinsAndSums() {
        let use = SessionUse(events: [
            Self.event(
                1, .context,
                [
                    "model": .string("old"), "contextWindow": .int(100_000),
                    "contextTokens": .int(1000), "inputTokens": .int(10),
                    "outputTokens": .int(5), "cacheReadTokens": .int(3),
                    "cacheWriteTokens": .int(4), "costUsd": .string("0.10"),
                ]),
            Self.event(2, .user, ["turn": .int(1)]),
            Self.event(3, .tool, ["tool": .string("Bash")]),
            Self.event(4, .tool),
            Self.event(
                5, .context,
                [
                    "model": .string("new"), "contextWindow": .int(200_000),
                    "contextTokens": .int(50_000), "inputTokens": .int(20),
                    "outputTokens": .int(15), "costUsd": .string("0.25"),
                ]),
        ])
        #expect(use.model == "new")
        #expect(use.contextWindow == 200_000)
        #expect(use.contextTokens == 50_000)
        #expect(use.contextFraction == 0.25)
        #expect(use.inputTokens == 30 && use.outputTokens == 20)
        #expect(use.cachedTokens == 7)
        #expect(abs((use.costUsd ?? 0) - 0.35) < 1e-9)
        #expect(use.turns == 1 && use.toolCalls == 2)
        #expect(use.hasAgentNumbers)
    }

    @Test func malformedAndNegativeAreIgnored() {
        let use = SessionUse(events: [
            Self.event(
                1, .context,
                [
                    "model": .int(4), "contextWindow": .int(-5),
                    "contextTokens": .string("many"), "inputTokens": .double(1.5),
                    "outputTokens": .double(.nan), "cacheReadTokens": .null,
                    "costUsd": .string("-3"),
                ]),
            Self.event(2, .net, ["bytesUp": .int(-9), "bytesDown": .string("x")]),
            Self.event(3, .context, nil),
            Self.event(4, .net, ["bytesUp": .array([])]),
        ])
        #expect(use.model == nil && use.contextWindow == nil && use.contextTokens == nil)
        #expect(use.inputTokens == nil && use.outputTokens == nil && use.cachedTokens == nil)
        #expect(use.costUsd == nil)
        #expect(use.bytesSent == 0 && use.bytesReceived == 0)
        #expect(use.requests == 2)
        #expect(use.contextFraction == nil)
    }

    @Test func overflowIsClamped() {
        let big = Int64.max - 1
        let use = SessionUse(events: [
            Self.event(1, .context, ["inputTokens": .int(big)]),
            Self.event(2, .context, ["inputTokens": .int(big)]),
            Self.event(3, .net, ["bytesUp": .int(big)]),
            Self.event(4, .net, ["bytesUp": .int(big)]),
        ])
        #expect(use.inputTokens == Int64.max)
        #expect(use.bytesSent == Int64.max)
    }

    @Test func fractionIsClamped() {
        let use = SessionUse(events: [
            Self.event(1, .context, ["contextWindow": .int(100), "contextTokens": .int(500)])
        ])
        #expect(use.contextFraction == 1)
        let zero = SessionUse(events: [
            Self.event(1, .context, ["contextWindow": .int(0), "contextTokens": .int(5)])
        ])
        #expect(zero.contextFraction == nil)
    }

    @Test func textForPeople() {
        #expect(SessionText.compact(950) == "950")
        #expect(SessionText.compact(12_400) == "12.4K")
        #expect(SessionText.compact(200_000) == "200K")
        #expect(SessionText.compact(999_990) == "1M")
        #expect(SessionText.compact(1_200_000) == "1.2M")
        #expect(SessionText.bytes(1_200_000) == "1.2 MB")
        #expect(SessionText.bytes(512) == "512 B")
        #expect(SessionText.duration(192) == "3m 12s")
        #expect(SessionText.duration(-4) == "0s")
        #expect(SessionText.duration(3900) == "1h 05m")
        #expect(SessionText.cost(0.354) == "$0.35")
        #expect(SessionText.percent(0.256) == "26%")
    }

    @Test func sideCallsAndToolResultsFollowTheContract() {
        let use = SessionUse(events: [
            Self.event(1, .user, ["turn": .int(1)]),
            Self.event(2, .user, ["turn": .int(1), "side": .int(1)]),
            Self.event(3, .tool, ["phase": .string("call")]),
            Self.event(4, .tool, ["phase": .string("result")]),
            Self.event(
                5, .context,
                ["model": .string("main"), "contextTokens": .int(500), "inputTokens": .int(10)]),
            Self.event(
                6, .context,
                [
                    "model": .string("title"), "contextTokens": .int(5), "inputTokens": .int(1),
                    "side": .int(1),
                ]),
        ])
        #expect(use.turns == 1)
        #expect(use.toolCalls == 1)
        #expect(use.model == "main")
        #expect(use.contextTokens == 500)
        #expect(use.inputTokens == 11)
    }

    @Test func costRowIsHiddenWithoutACost() {
        let without = SessionUse(events: [Self.event(1, .user, ["turn": .int(1)])])
        #expect(without.hasAgentNumbers)
        #expect(!without.agentLines.contains { $0.key == "Cost" })
        let with = SessionUse(events: [Self.event(1, .context, ["costUsd": .string("0.5")])])
        #expect(with.agentLines.contains { $0.key == "Cost" })
    }
}
