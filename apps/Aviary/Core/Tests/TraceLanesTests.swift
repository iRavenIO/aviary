import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct TraceLanesTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func event(
        _ id: Int, _ kind: EventKind, seconds: Double, toolUseId: String? = nil,
        status: EventStatus = .ok, _ attrs: [String: RecordJSON] = [:]
    ) -> Event {
        Event(
            runId: runId, id: id, ts: EpochMicroseconds(seconds * 1_000_000), kind: kind,
            source: .hostGateway, trust: .agent, toolUseId: toolUseId, summary: "s",
            status: status, attrs: .object(attrs))
    }

    /// Turn 1: prompt at 0 s, a model call of 4 s ending at 5 s, a tool from 5 s to 8 s.
    /// Turn 2: prompt at 10 s, a model call of 2 s ending at 14 s, a tool from 14 s that runs.
    private static let run: [Event] = [
        event(1, .user, seconds: 0, ["turn": .int(1)]),
        event(2, .context, seconds: 5, ["turn": .int(1), "durationMs": .int(4000)]),
        event(
            3, .tool, seconds: 5, toolUseId: "a", status: .running,
            ["turn": .int(1), "phase": .string("call")]),
        event(
            4, .tool, seconds: 8, toolUseId: "a", status: .error,
            ["turn": .int(1), "phase": .string("result")]),
        event(5, .user, seconds: 10, ["turn": .int(2)]),
        event(6, .context, seconds: 14, ["turn": .int(2), "durationMs": .int(2000)]),
        event(
            7, .tool, seconds: 14, toolUseId: "b", status: .running,
            ["turn": .int(2), "phase": .string("call")]),
    ]

    @Test func noStepsGiveNoMarks() {
        let layout = TraceLanes.layout(events: [], mode: .duration)
        #expect(layout.marks.isEmpty)
        #expect(layout.total == 1)
        let host = Self.event(1, .net, seconds: 1)
        #expect(TraceLanes.layout(events: [host], mode: .turns).marks.isEmpty)
    }

    /// A valid `advisor` step is a point on its own lane; an `advisor` event
    /// that does not pass the strict check gives no mark.
    @Test func advisorStepsHaveTheirOwnLane() throws {
        let step = AdvisorStep(domain: .context, suggestionId: .passedWarnMark, result: .shown)
        let good = try #require(step.event(runId: Self.runId, at: 6_000_000))
        var forged = good
        forged.trust = .agent
        let layout = TraceLanes.layout(events: Self.run + [good, forged], mode: .duration)
        let marks = layout.marks(in: .advisor)
        #expect(marks.count == 1)
        #expect(marks.first?.start == marks.first?.end)
    }

    /// A valid `browser` step is a point on its own lane; one that does not pass
    /// the strict check gives no mark.
    @Test func browserStepsHaveTheirOwnLane() throws {
        let step = BrowserStep(actor: .agent, method: "Page.navigate", url: "https://example.com/")
        let good = try #require(step.event(runId: Self.runId, at: 6_000_000))
        var forged = good
        forged.trust = .agent
        let layout = TraceLanes.layout(events: Self.run + [good, forged], mode: .duration)
        let marks = layout.marks(in: .browser)
        #expect(marks.count == 1)
        #expect(marks.first?.start == marks.first?.end)
    }

    @Test func durationPlacesMarksInSeconds() {
        let layout = TraceLanes.layout(events: Self.run, mode: .duration)
        #expect(layout.total == 14)
        let input = layout.marks(in: .input)
        #expect(input.map(\.start) == [0, 10])
        let model = layout.marks(in: .model)
        #expect(model.map(\.start) == [1, 12])
        #expect(model.map(\.end) == [5, 14])
        let tools = layout.marks(in: .tools)
        #expect(tools.map(\.start) == [5, 14])
        #expect(tools[0].end == 8)
        #expect(tools[0].failed)
        #expect(!tools[0].running)
        #expect(tools[1].running)
        #expect(tools[1].end == 14)
    }

    @Test func turnsGiveEveryTurnTheSameWidth() {
        let layout = TraceLanes.layout(events: Self.run, mode: .turns)
        #expect(layout.total == 2)
        for mark in layout.marks {
            let turn = mark.id <= 4 ? 0.0 : 1.0
            #expect(mark.start >= turn && mark.end <= turn + 1)
        }
        // Turn 1 spans 0 to 8 s: the prompt is at its start, the tool ends at its end.
        #expect(layout.marks(in: .input)[0].start == 0)
        #expect(layout.marks(in: .tools)[0].end == 1)
    }

    @Test func callsGiveEveryModelCallTheSameWidth() {
        let layout = TraceLanes.layout(events: Self.run, mode: .calls)
        let model = layout.marks(in: .model)
        #expect(model.map(\.start) == [0, 1])
        #expect(model.map(\.end) == [1, 2])
        #expect(layout.total >= 2)
        // The prompt of turn 2 comes after the first call and before the second.
        let second = layout.marks(in: .input)[1]
        #expect(second.start >= 1 && second.start <= 2)
    }

    @Test func sideCallsAreLeftOutUnlessAsked() {
        let side = Self.event(
            9, .context, seconds: 20, ["side": .int(1), "durationMs": .int(1000)])
        let events = Self.run + [side]
        #expect(TraceLanes.layout(events: events, mode: .duration).marks.count == 7 - 1)
        #expect(
            TraceLanes.layout(events: events, mode: .duration, includeSide: true).marks.count == 7)
    }

    @Test func aModelMarkScrollsToItsAnswer() {
        let events = [
            Self.event(1, .user, seconds: 0, ["turn": .int(1)]),
            Self.event(2, .assistant, seconds: 1, ["turn": .int(1)]),
            Self.event(3, .context, seconds: 2, ["turn": .int(1), "durationMs": .int(1000)]),
            Self.event(4, .assistant, seconds: 3, ["turn": .int(1)]),
            Self.event(5, .context, seconds: 4, ["turn": .int(1), "durationMs": .int(1000)]),
        ]
        let model = TraceLanes.layout(events: events, mode: .duration).marks(in: .model)
        #expect(model.map(\.rowId) == [2, 4])
    }

    @Test func badInputNeverCrashes() {
        let odd = Self.event(1, .context, seconds: 1, ["durationMs": .int(Int64.max)])
        let layout = TraceLanes.layout(events: [odd], mode: .duration)
        #expect(layout.marks.count == 1)
        #expect(layout.total > 0)
    }

    @Test func filesAndMemoryAreAlwaysShown() {
        #expect(TraceLaneKind.allCases.filter(\.alwaysShown) == [.files, .memory])
    }

    @MainActor @Test func aSummaryOnlyCallMarksTheFilesLaneWithItsOp() {
        let read = TraceViewTests.event(
            1, .tool, seconds: 1, toolUseId: "r", status: .running,
            summary: #"Read {"file_path":"/p/CLAUDE.md"}"#,
            ["phase": .string("call"), "tool": .string("Read")])
        let layout = TraceLanes.layout(events: [read], mode: .duration)
        #expect(layout.marks(in: .files).map(\.op) == [.read])
        #expect(layout.marks(in: .memory).map(\.op) == [.read])
        #expect(layout.marks(in: .tools).first?.op == nil)
    }

    @Test func theFirstFigureIsNotNamedLikeTheRunsDuration() {
        #expect(TraceLanes.figures(events: []).durationTitle == "First to last step")
        let range = TraceTimeRange(start: 0, end: 1)
        #expect(TraceLanes.figures(events: [], range: range).durationTitle == "Selected")
    }
}
