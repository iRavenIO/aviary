import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon that answers `events` with one fixed list.
private final class SplitEventsClient: EventsClient, @unchecked Sendable {
    let list: [Event]
    init(_ list: [Event]) { self.list = list }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        let pool = list.filter { e in request.kinds.map { $0.contains(e.kind) } ?? true }
        return EventsPage(events: pool, lastId: pool.last?.id ?? 0, hasMore: false, state: .running)
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        NetworkCoverage(
            connections: 0, inspected: 0, metadataOnly: 0, blocked: 0, droppedIPv6Packets: 0)
    }
}

/// Renders the session panel's context split, in both colour schemes, to
/// `.build/render/`. It checks only that each image is a non-empty PNG; looks are judged by a
/// person.
@MainActor @Suite struct SessionPanelContextSplitRenderTests {
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static let events: [Event] = [
        Event(
            runId: rawRunId, id: 1, ts: ModelFixture.ago(600), kind: .context,
            source: .hostGateway, trust: .host, summary: "Context", status: .ok,
            attrs: .object([
                "model": .string("claude-sonnet"), "contextWindow": .int(200_000),
                "contextTokens": .int(48_000), "inputTokens": .int(2_000),
                "outputTokens": .int(1_500), "cacheReadTokens": .int(44_500),
                TraceKeys.systemPromptBytes: .int(42_000), TraceKeys.toolDefsBytes: .int(38_000),
                TraceKeys.mcpToolDefsBytes: .int(9_000), TraceKeys.userTextBytes: .int(2_500),
                TraceKeys.agentTextBytes: .int(6_000), TraceKeys.toolCallsBytes: .int(4_000),
                TraceKeys.toolResultsBytes: .int(60_000), TraceKeys.remindersBytes: .int(3_000),
                TraceKeys.otherBytes: .int(20_000),
            ]))
    ]

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func contextSplit(scheme: ColorScheme) async throws {
        let run = ModelFixture.sampleRuns[0]
        let sleep: @Sendable (TimeInterval) async -> Void = { _ in
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
        let feed = EventFeed(client: SplitEventsClient(Self.events), runId: run.id, sleep: sleep)
        await feed.fetch()
        let use = SessionUse(events: feed.events)
        #expect(use.contextSplit.count == 10)
        #expect(use.contextFree?.tokens == 152_000)

        let view = RunSessionPanel(run: run, now: ModelFixture.now, feed: feed, settings: nil)
            .frame(width: ShellPanelMetrics.idealWidth, height: 900)
            .background(Color(nsColor: scheme == .dark ? .black : .white))
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: view)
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
                "runs-session-context-split-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// The context list: the three largest parts, the largest first, then the others as one.
    @Test func theContextListIsSorted() {
        func share(_ kind: ContextPart.Kind, _ tokens: Int64) -> ContextShare {
            ContextShare(kind: kind, tokens: tokens, scale: 100)
        }
        let rows = [
            share(.systemPrompt, 10), share(.tools, 40), share(.mcpTools, 10),
            share(.userText, 20), share(.reminders, 5),
        ]
        let many = ContextSplitView.parts(rows)
        #expect(many.large.map(\.kind) == [.tools, .userText, .systemPrompt])
        #expect(many.small.map(\.kind) == [.mcpTools, .reminders])
        // One small part stands for itself.
        let four = ContextSplitView.parts(Array(rows.prefix(4)))
        #expect(four.large.count == 4 && four.small.isEmpty)
    }
}
