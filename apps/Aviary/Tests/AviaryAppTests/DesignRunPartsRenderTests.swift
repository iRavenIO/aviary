import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// What no other picture of a run shows: marks of the lanes that touch, a request without its parts
/// in the chart of the Context tab, and the focus rings of controls that stand side by side. The
/// pictures go to `.build/render/t6-*`; looks are judged by a person.
@MainActor @Suite struct DesignRunPartsRenderTests {
    private static func write(
        _ view: some View, name: String, scheme: ColorScheme, width: CGFloat
    ) throws {
        let framed =
            view
            .padding(Tokens.Spacing.xl)
            .frame(width: width)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
            .environment(\.avLoadingDelay, 0)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        let folder = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(
            to: folder.appendingPathComponent(
                "t6-\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// Marks that have no room side by side are one mark with their number.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func marksThatTouch(scheme: ColorScheme) throws {
        let tool = SwimlaneItem.type(named: "TOOL")
        let files = [30.0, 31, 33, 120, 240, 242, 244, 246, 400].enumerated().map {
            SwimlaneItem(id: 100 + $0.offset, type: tool, start: $0.element)
        }
        let strip = SwimlaneStrip(
            items: SwimlaneItem.fixtures, duration: 600,
            extraLanes: [
                SwimlaneLaneSpec(
                    name: "Files", style: .files, items: files,
                    markStyles: Dictionary(
                        uniqueKeysWithValues: files.map {
                            (
                                $0.id,
                                $0.id.isMultiple(of: 2)
                                    ? SwimlaneMarkStyle(symbol: "eye", name: "Read")
                                    : SwimlaneMarkStyle(symbol: "pencil", name: "Edit")
                            )
                        })),
                SwimlaneLaneSpec(
                    name: "Browser", style: .memory,
                    items: [300.0, 303, 306].enumerated().map {
                        SwimlaneItem(id: 200 + $0.offset, type: tool, start: $0.element)
                    },
                    markStyles: Dictionary(
                        uniqueKeysWithValues: (200..<203).map {
                            ($0, SwimlaneMarkStyle(symbol: "globe", name: "Browser step"))
                        })),
            ],
            turnLines: [
                SwimlaneVLine(x: 0, label: "Turn 1"), SwimlaneVLine(x: 230, label: "Turn 2"),
                SwimlaneVLine(x: 390, label: "Turn 3"),
            ])
        try Self.write(strip, name: "marks-that-touch", scheme: scheme, width: 760)
    }

    private static func request(_ id: Int, tokens: Int64, parts: Bool) -> Event {
        var attrs: [String: RecordJSON] = [
            "model": .string("claude-sonnet"), TraceKeys.contextWindow: .int(1_000_000),
            TraceKeys.contextTokens: .int(tokens), TraceKeys.turn: .int(Int64((id + 1) / 2)),
            TraceKeys.cacheReadTokens: .int(tokens - 9_000),
            TraceKeys.cacheWriteTokens: .int(8_000), TraceKeys.inputTokens: .int(1_000),
        ]
        if parts {
            let shares: [(String, Double)] = [
                (TraceKeys.systemPromptBytes, 0.1), (TraceKeys.toolDefsBytes, 0.25),
                (TraceKeys.mcpToolDefsBytes, 0.05), (TraceKeys.userTextBytes, 0.02),
                (TraceKeys.agentTextBytes, 0.05), (TraceKeys.toolCallsBytes, 0.03),
                (TraceKeys.toolResultsBytes, 0.5), (TraceKeys.remindersBytes, 0),
                (TraceKeys.otherBytes, 0),
            ]
            for (key, share) in shares {
                attrs[key] = .int(Int64(Double(tokens) * 4 * share))
            }
        }
        return Event(
            runId: RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!, id: id,
            ts: ModelFixture.ago(Double(700 - id * 40)), kind: .context, source: .hostGateway,
            trust: .host, summary: "Request", status: .ok,
            attrs: .object(attrs))
    }

    /// The requests whose parts are not known are a quiet band with its words in the key.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func requestsWithoutTheirParts(scheme: ColorScheme) throws {
        let events = (1...10).map {
            Self.request($0, tokens: Int64(60_000 + $0 * 22_000), parts: !(5...6).contains($0))
        }
        let timeline = ContextTimeline(series: ContextSeries(events: events))
        #expect(timeline.points.count == 10)
        let view = SectionCard("Context over time") { ContextOverTime(timeline: timeline) }
        try Self.write(view, name: "chart-with-a-gap", scheme: scheme, width: 860)
    }

    /// Every control has the ring here; in the app only one has it. A ring never covers its
    /// neighbour.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func focusRings(scheme: ColorScheme) throws {
        let tabs = [
            PillTab(id: 0, title: "Terminal", symbol: "terminal"),
            PillTab(id: 1, title: "Changes", symbol: "plusminus", count: 3),
            PillTab(id: 2, title: "Network", symbol: "network"),
        ]
        let view = VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            PillTabBar(tabs: tabs, selection: .constant(1))
            FilterChips(
                options: [
                    (id: 0, title: "All"), (id: 1, title: "Active"), (id: 2, title: "Failed"),
                ],
                selection: .constant(0))
            HStack(spacing: Tokens.Spacing.s) {
                Button("Review changes") {}.buttonStyle(.primaryPill)
                Button("Resume") {}.buttonStyle(.secondaryPill)
                Button("Delete run") {}.buttonStyle(.destructivePill)
            }
        }
        .environment(\.shownControlState, ShownControlState(focused: true))
        try Self.write(view, name: "focus-rings", scheme: scheme, width: 480)
    }
}
