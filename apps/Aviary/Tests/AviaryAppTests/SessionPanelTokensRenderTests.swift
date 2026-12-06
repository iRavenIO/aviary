import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon that answers `events` with one fixed list.
private final class TokensEventsClient: EventsClient, @unchecked Sendable {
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

/// Renders the session panel with its Tokens section (ruling G1), in both colour schemes, to
/// `.build/render/`. It checks only that each image is a non-empty PNG; looks are judged by a
/// person.
@MainActor @Suite struct SessionPanelTokensRenderTests {
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static func context(_ id: Int, _ attrs: [String: RecordJSON]) -> Event {
        Event(
            runId: rawRunId, id: id, ts: ModelFixture.ago(Double(700 - id * 40)), kind: .context,
            source: .hostGateway, trust: .host, summary: "Context", status: .ok,
            attrs: .object(attrs))
    }

    /// Two models, one side call, and no cache write reported.
    private static let events: [Event] = [
        context(
            1,
            [
                "model": .string("claude-sonnet"), "contextWindow": .int(200_000),
                "contextTokens": .int(12_400), "inputTokens": .int(11_800),
                "outputTokens": .int(640), "cacheReadTokens": .int(8_000),
            ]),
        context(
            2,
            [
                "model": .string("claude-haiku"), "inputTokens": .int(420),
                "outputTokens": .int(12), "side": .int(1),
            ]),
        context(
            3,
            [
                "model": .string("claude-sonnet"), "contextWindow": .int(200_000),
                "contextTokens": .int(31_000), "inputTokens": .int(2_100),
                "outputTokens": .int(1_900), "cacheReadTokens": .int(12_400),
            ]),
    ]

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func tokensSection(scheme: ColorScheme) async throws {
        let run = ModelFixture.sampleRuns[0]
        let sleep: @Sendable (TimeInterval) async -> Void = { _ in
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
        let feed = EventFeed(client: TokensEventsClient(Self.events), runId: run.id, sleep: sleep)
        await feed.fetch()
        let use = SessionUse(events: feed.events)
        #expect(use.tokenLines.first { $0.key == "Cache write" }?.value == SessionText.notReported)
        #expect(use.modelTokenLines.map(\.key) == ["claude-sonnet", "claude-haiku"])

        let view = RunSessionPanel(run: run, now: ModelFixture.now, feed: feed, settings: nil)
            .frame(width: ShellPanelMetrics.idealWidth, height: 760)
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
                "runs-session-tokens-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// Owner's request, 6 December 2026: the split of the session and of each turn. A call
    /// before the first prompt counts to turn 1; a side call counts to its turn; a turn with no
    /// reported call is left out.
    @Test func tokensAreSplitByTurn() {
        func user(_ id: Int) -> Event {
            Event(
                runId: Self.rawRunId, id: id, ts: ModelFixture.ago(Double(700 - id * 40)),
                kind: .user, source: .hostGateway, trust: .host, summary: "Prompt", status: .ok,
                attrs: .object([:]))
        }
        let events = [
            Self.events[0], user(4), Self.events[1], Self.events[2], user(5), user(6),
            Self.context(7, ["inputTokens": .int(100), "cacheWriteTokens": .int(900)]),
        ]
        let use = SessionUse(events: events)
        #expect(use.turnTokens.map(\.turn) == [1, 3])
        #expect(
            use.turnTokens[0].split
                == TokenSplit(input: 14_320, cacheRead: 20_400, cacheWrite: 0, output: 2_552))
        #expect(use.turnTokens[1].split == TokenSplit(input: 100, cacheWrite: 900))
        #expect(use.tokenSplit?.total == use.totalTokens)
        #expect(TokenUseBar.turnText(use.turnTokens[1]) == "Turn 3 · 1K · 0% from cache")
        #expect(TokenSplit().cacheHit == nil)
        #expect(SessionUse(events: [user(1)]).tokenSplit == nil)
    }
}
