import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon that answers `events` with one fixed list.
private final class FixedEventsClient: EventsClient, @unchecked Sendable {
    let list: [Event]
    init(_ list: [Event]) { self.list = list }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        let pool = list.filter { e in request.kinds.map { $0.contains(e.kind) } ?? true }
        return EventsPage(events: pool, lastId: pool.last?.id ?? 0, hasMore: false, state: .running)
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        NetworkCoverage(
            connections: 12, inspected: 10, metadataOnly: 2, blocked: 1, droppedIPv6Packets: 0)
    }
}

/// Renders the Runs page in list mode and in trace mode (host-only data, and a reported
/// context), in both colour schemes, to `.build/render/`. It checks only that each image is a
/// non-empty PNG; looks are judged by a person.
@MainActor @Suite struct RunsTraceRenderTests {
    private static let runId = ModelFixture.sampleRuns[0].id
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(_ view: V, name: String, scheme: ColorScheme) throws {
        let framed =
            view
            .frame(width: 1100, height: 680)
            .background(Color(nsColor: scheme == .dark ? .black : .white))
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

    private static func event(
        _ id: Int, _ kind: EventKind, _ summary: String, status: EventStatus = .ok,
        attrs: [String: RecordJSON] = [:]
    ) -> Event {
        Event(
            runId: rawRunId, id: id, ts: ModelFixture.ago(Double(700 - id * 40)), kind: kind,
            source: .hostGateway, trust: .host, summary: summary, status: status,
            attrs: .object(attrs))
    }

    private static func net(_ id: Int, _ host: String, _ path: String) -> Event {
        event(
            id, .net, "GET \(host)\(path) · 200 · 1.2 MB",
            attrs: [
                "protocol": .string("https"), "visibility": .string("inspected"),
                "method": .string("GET"), "host": .string(host), "path": .string(path),
                "status": .int(200), "bytesUp": .int(512), "bytesDown": .int(1_258_291),
                "durationMs": .int(250),
            ])
    }

    private static let hostOnly: [Event] = [
        event(1, .lifecycle, "Run started"),
        net(2, "registry.npmjs.org", "/express"),
        net(3, "api.anthropic.com", "/v1/messages"),
        event(
            4, .blocked, "CONNECT evil.test:443 blocked", status: .blocked,
            attrs: ["host": .string("evil.test"), "reason": .string("not on the allowlist")]),
    ]

    private static let withContext: [Event] =
        hostOnly + [
            event(5, .user, "Fix the failing test in the parser", attrs: ["turn": .int(1)]),
            event(
                6, .tool, "Bash: swift test",
                attrs: ["turn": .int(1), "tool": .string("Bash"), "durationMs": .int(4200)]),
            event(
                7, .context, "Context 12.4K of 200K",
                attrs: [
                    "model": .string("claude-sonnet"), "contextWindow": .int(200_000),
                    "contextTokens": .int(12_400), "inputTokens": .int(11_800),
                    "outputTokens": .int(640), "cacheReadTokens": .int(8_000),
                    "costUsd": .string("0.0421"),
                ]),
        ]

    private func page(events: [Event], trace: Bool, scheme: ColorScheme, name: String) async throws
    {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        model.selectedRunID = Self.runId
        let client = FixedEventsClient(events)
        let sleep: @Sendable (TimeInterval) async -> Void = { _ in
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
        let run = try #require(model.selectedRun)
        let timeline = RunTimelineModel(
            client: client, runId: run.id, runActive: true, sleep: sleep)
        await timeline.refresh()
        let network = RunNetworkModel(client: client, runId: run.id, runActive: true, sleep: sleep)
        await network.refresh()
        let feed = EventFeed(
            client: client, runId: run.id, kinds: [.net, .blocked, .context, .user, .tool],
            sleep: sleep)
        await feed.fetch()
        let view = RunsPage(
            model: model, now: { ModelFixture.now }, startsInTrace: trace,
            traceBuilder: { run, showsPanel in
                RunTracePage(
                    run: run, now: ModelFixture.now, showsPanel: showsPanel, timeline: timeline,
                    network: network, feed: feed)
            })
        try render(view, name: name, scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func listMode(scheme: ColorScheme) async throws {
        try await page(events: [], trace: false, scheme: scheme, name: "runs-list-mode")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func traceHostOnly(scheme: ColorScheme) async throws {
        try await page(events: Self.hostOnly, trace: true, scheme: scheme, name: "runs-trace-host")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func traceWithContext(scheme: ColorScheme) async throws {
        try await page(
            events: Self.withContext, trace: true, scheme: scheme, name: "runs-trace-context")
    }

    @Test func panelHidesUnderNineHundred() {
        #expect(RunsLayout.showsPanel(pageWidth: 899, hidden: false) == false)
        #expect(RunsLayout.showsPanel(pageWidth: 900, hidden: false))
        #expect(RunsLayout.showsPanel(pageWidth: 1200, hidden: true) == false)
    }
}
