import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The over-time chart, the cache bars and the turns list to `.build/render/`:
/// 20 main requests over 6 turns, one compaction, two subagent requests. The tests check only
/// that each image is a non-empty PNG; looks are judged by a person.
@MainActor @Suite struct ContextTimelineRenderTests {
    static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static func context(
        _ id: Int, tokens: Int64, turn: Int, cls: String? = nil, sizes: Bool = true,
        read: Int64, write: Int64, input: Int64
    ) -> Event {
        var attrs: [String: RecordJSON] = [
            "model": .string("claude-sonnet"), TraceKeys.contextWindow: .int(1_000_000),
            TraceKeys.contextTokens: .int(tokens), TraceKeys.turn: .int(Int64(turn)),
            TraceKeys.cacheReadTokens: .int(read), TraceKeys.cacheWriteTokens: .int(write),
            TraceKeys.inputTokens: .int(input), TraceKeys.outputTokens: .int(900),
        ]
        if let cls { attrs[TraceKeys.requestClass] = .string(cls) }
        if sizes {
            // The tool results grow with the request; the fixed parts stay.
            let grow = Int64(tokens / 40)
            attrs[TraceKeys.systemPromptBytes] = .int(42_000)
            attrs[TraceKeys.toolDefsBytes] = .int(38_000)
            attrs[TraceKeys.mcpToolDefsBytes] = .int(12_000)
            attrs[TraceKeys.userTextBytes] = .int(4_500 + grow / 8)
            attrs[TraceKeys.agentTextBytes] = .int(6_000 + grow / 4)
            attrs[TraceKeys.toolCallsBytes] = .int(3_000 + grow / 6)
            attrs[TraceKeys.toolResultsBytes] = .int(20_000 + grow)
            attrs[TraceKeys.remindersBytes] = .int(3_000)
            attrs[TraceKeys.otherBytes] = .int(0)
        }
        return Event(
            runId: runId, id: id, ts: ModelFixture.ago(Double(4_000 - id * 10)), kind: .context,
            source: .hostGateway, trust: .host, summary: "Context", status: .ok,
            attrs: .object(attrs))
    }

    private static let started = Event(
        runId: runId, id: 1, ts: ModelFixture.ago(4_100), kind: .lifecycle, source: .hostVM,
        trust: .host, summary: "Run started", status: .ok,
        attrs: .object(["state": .string("running"), "compactAt": .int(400_000)]))

    /// 20 main requests over 6 turns (3, 4, 3, 4, 3, 3), a compaction in turn 4, and two
    /// subagent requests in turns 2 and 5.
    static var events: [Event] {
        let sizes: [Int64] = [
            30_000, 42_000, 55_000, 90_000, 105_000, 120_000, 150_000, 190_000, 230_000,
            250_000, 290_000, 330_000, 380_000, 40_000, 55_000, 70_000, 95_000, 110_000,
            140_000, 160_000,
        ]
        let turnOf = [1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 6, 6, 6]
        var out = [started]
        var id = 2
        for (i, tokens) in sizes.enumerated() {
            out.append(
                context(
                    id, tokens: tokens, turn: turnOf[i], read: tokens * 8 / 10,
                    write: i % 4 == 0 ? tokens / 6 : tokens / 30, input: 600 + Int64(i) * 40))
            id += 1
            if i == 4 || i == 15 {
                out.append(
                    context(
                        id, tokens: 48_000, turn: turnOf[i], cls: "subagent", sizes: true,
                        read: 30_000, write: 6_000, input: 900))
                id += 1
            }
            if i == 12 {
                out.append(
                    context(
                        id, tokens: 36_000, turn: 4, cls: "compaction", sizes: false, read: 0,
                        write: 36_000, input: 400))
                id += 1
            }
        }
        return out
    }

    private func write(
        _ view: some View, name: String, scheme: ColorScheme, height: CGFloat
    ) throws {
        let framed =
            view
            .frame(width: 900, height: height)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func overTime(scheme: ColorScheme) throws {
        let series = ContextSeries(events: Self.events)
        let timeline = ContextTimeline(series: series)
        #expect(timeline.points.count == 20)
        #expect(timeline.turnStarts.count == 6)
        #expect(timeline.compactionMarks.count == 1)
        let view = RunContextTab(events: Self.events, loaded: true, selectedRequest: 10)
            .padding(16)
        try write(view, name: "context-over-time", scheme: scheme, height: 1_500)
    }

    @Test func turns() throws {
        let timeline = ContextTimeline(series: ContextSeries(events: Self.events))
        #expect(timeline.turns.count == 6)
        #expect(timeline.turns.flatMap(\.lines).filter { $0.kind == .subagent }.count == 2)
        let view = ContextTurnsList(rows: timeline.turns).padding(16)
        try write(view, name: "context-turns", scheme: .dark, height: 900)
    }
}

/// The subagents section and the tools section.
@MainActor @Suite struct ContextToolsRenderTests {
    private static var directory: URL { ContextTimelineRenderTests.renderDirectory }

    private static func tool(_ id: Int, use: String, type: String) -> Event {
        Event(
            runId: ContextTimelineRenderTests.runId, id: id,
            ts: ModelFixture.ago(3_000 - Double(id)),
            kind: .tool, source: .hostGateway, trust: .host, toolUseId: use, summary: "Agent",
            status: .ok,
            attrs: .object([
                "tool": .string("Agent"), "phase": .string("call"),
                "input": .string("{\"subagent_type\":\"\(type)\",\"description\":\"Look around\"}"),
            ]))
    }

    private static func result(_ id: Int, use: String) -> Event {
        Event(
            runId: ContextTimelineRenderTests.runId, id: id,
            ts: ModelFixture.ago(3_000 - Double(id)),
            kind: .tool, source: .hostGateway, trust: .host, toolUseId: use, summary: "Agent",
            status: .ok, attrs: .object(["tool": .string("Agent"), "phase": .string("result")]))
    }

    /// Two calls whose windows overlap, one with a result and one without.
    static var events: [Event] {
        var out = ContextTimelineRenderTests.events
        // Ids above the fixture's own so the windows hold its subagent requests.
        let base = (out.map(\.id).max() ?? 0) + 1
        out.append(tool(base, use: "a", type: "Explore"))
        out.append(tool(base + 1, use: "b", type: "Plan"))
        for i in 0..<3 {
            var e = ContextTimelineRenderTests.events.first { $0.requestClass == .subagent }!
            e.id = base + 2 + i
            out.append(e)
        }
        out.append(result(base + 5, use: "a"))
        return out
    }

    private func write(_ view: some View, name: String, height: CGFloat) throws {
        let framed =
            view
            .frame(width: 900, height: height)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.directory, withIntermediateDirectories: true)
        try png.write(to: Self.directory.appendingPathComponent("\(name)-dark.png"))
    }

    @Test func subagents() throws {
        let events = Self.events
        let calls = SubagentLinks.calls(events: events)
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.requestCount == 3 })
        #expect(calls[0].hasShared)
        let view = ContextSubagentsView(
            calls: calls, events: events, initiallyOpen: [calls[1].id]
        ).padding(16)
        try write(view, name: "context-subagents", height: 560)
    }

    @Test func tools() throws {
        let model = RunToolsModel(
            runId: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", runActive: true,
            servers: [
                McpServerRow(name: "github", source: .project, transport: .stdio, way: nil),
                McpServerRow(name: "linear", source: .project, transport: .http, way: nil),
                McpServerRow(name: "notion", source: .claudeUser, transport: .http, way: .connect),
                McpServerRow(name: "idle", source: .claudeUser, transport: .stdio, way: .off),
            ], disabled: ["linear"], pendingRestart: true)
        var events = ContextTimelineRenderTests.events
        events.append(
            Event(
                runId: ContextTimelineRenderTests.runId, id: 900, ts: ModelFixture.ago(100),
                kind: .tool, source: .hostGateway, trust: .host, toolUseId: "r", summary: "Read",
                status: .ok,
                attrs: .object(["tool": .string("Read"), "phase": .string("call")])))
        let view = ContextToolsView(model: model, events: events).padding(16)
        try write(view, name: "context-tools", height: 520)
    }
}
