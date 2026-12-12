import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The Subagents group of the session panel (owner's request, 6 December 2026).
@Suite struct SubagentListTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(
        _ id: Int, _ kind: EventKind, use: String? = nil, _ attrs: [String: RecordJSON]
    ) -> Event {
        Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: kind,
            source: .hostGateway, trust: .host, toolUseId: use, summary: "s", status: .ok,
            attrs: .object(attrs))
    }

    @Test func rowsNameModelAndState() {
        let rows = SubagentList.rows(events: [
            Self.event(
                1, .tool, use: "a",
                [
                    "tool": .string("Agent"), "phase": .string("call"),
                    "input": .string(
                        #"{"subagent_type":"Explore","description":"Find it","model":"haiku"}"#),
                ]),
            Self.event(
                2, .tool, use: "b",
                [
                    "tool": .string("Task"), "phase": .string("call"),
                    "input": .string(#"{"description":"Build it","prompt":"long text cut"#),
                ]),
            Self.event(
                3, .context,
                ["requestClass": .string("subagent"), "model": .string("claude-sonnet-5-5")]),
            Self.event(4, .tool, use: "a", ["tool": .string("Agent"), "phase": .string("result")]),
            Self.event(5, .tool, use: "c", ["tool": .string("Read"), "phase": .string("call")]),
        ])
        #expect(rows.count == 2)
        #expect(rows[0].name == "Explore" && rows[0].model == "Haiku" && !rows[0].isRunning)
        #expect(rows[0].detail == "Find it")
        #expect(rows[1].name == "general-purpose" && rows[1].model == "Sonnet 5.5")
        #expect(rows[1].isRunning)
    }
}
