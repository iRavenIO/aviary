import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon that answers `events` with one fixed list.
private final class StaticEventsClient: EventsClient, @unchecked Sendable {
    let list: [Event]
    let coverage: NetworkCoverage

    init(_ list: [Event], coverage: NetworkCoverage = NetworkCoverage()) {
        self.list = list
        self.coverage = coverage
    }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        let pool = list.filter { e in request.kinds.map { $0.contains(e.kind) } ?? true }
        return EventsPage(
            events: pool, lastId: pool.last?.id ?? 0, hasMore: false, state: .running)
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage { coverage }
}

/// A daemon that answers the run's settings with fixed rows: the mode and a block list.
private final class BlockListSettingsClient: RunSettingsClient, @unchecked Sendable {
    let rows: [RunSettingRow]

    init(mode: String, deny: [String]) {
        rows = [
            RunSettingRow(key: "run.network.mode", value: mode, level: .project, savable: true),
            RunSettingRow(
                key: "run.network.deny", value: deny.joined(separator: ", "), values: deny,
                level: .project, savable: true, projectValues: deny),
        ]
    }

    func runSettings(runId: String) async throws -> RunSettingsReply {
        RunSettingsReply(runId: runId, rows: rows)
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        SetProjectSettingReply(runId: runId, key: key, value: value, values: values)
    }
}

/// Renders the Timeline and Network tabs, in both colour schemes, to `.build/render/`. It checks
/// only that each image is a non-empty PNG; looks are judged by a person.
@MainActor @Suite struct TimelineRenderTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(_ view: V, name: String, scheme: ColorScheme) throws {
        let framed =
            view
            .padding(16)
            .frame(width: 1000, height: 640, alignment: .topLeading)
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
        trust: Trust = .host, source: EventSource = .hostGateway,
        attrs: [String: RecordJSON] = [:]
    ) -> Event {
        Event(
            runId: runId, id: id, ts: ModelFixture.ago(Double(120 - id * 4)), kind: kind,
            source: source, trust: trust, summary: summary, status: status,
            attrs: .object(attrs))
    }

    private static func net(
        _ id: Int, host: String, path: String, method: String = "GET", status: Int64 = 200,
        visibility: String = "inspected", trust: Trust = .host
    ) -> Event {
        event(
            id, .net, "\(method) \(host)\(path) · \(status) · 1.2 MB",
            status: status >= 400 ? .error : .ok, trust: trust,
            attrs: [
                "protocol": .string("https"), "visibility": .string(visibility),
                "method": .string(method), "host": .string(host), "path": .string(path),
                "status": .int(status), "bytesUp": .int(512), "bytesDown": .int(1_258_291),
                "durationMs": .int(1250), "ruleId": .string("allow-all"),
            ])
    }

    private static let sample: [Event] = [
        event(1, .lifecycle, "Run started", source: .hostVM),
        event(
            2, .dns, "DNS registry.npmjs.org",
            attrs: ["host": .string("registry.npmjs.org"), "visibility": .string("metadata-only")]),
        net(3, host: "registry.npmjs.org", path: "/express"),
        net(4, host: "api.anthropic.com", path: "/v1/messages", method: "POST"),
        event(
            5, .blocked, "CONNECT evil.test:443 blocked", status: .blocked,
            attrs: [
                "host": .string("evil.test"), "protocol": .string("https"),
                "reason": .string("not on the allowlist"),
            ]),
        net(6, host: "example.com", path: "/missing", status: 404),
        event(7, .alert, "Unusual request rate", status: .error, source: .hostMonitor),
        // A flow that failed without a response is a net event with status error.
        event(
            8, .net, "https slow.example:443 · timed out", status: .error,
            attrs: ["host": .string("slow.example"), "protocol": .string("https")]),
        // A sample of the fourth glyph: a request the agent sent and the host saw. The daemon
        // sends trust host for network events; this row only shows the glyph.
        net(9, host: "sample.example", path: "/agent-glyph", trust: .agent),
    ]

    private func timelineModel(_ events: [Event], active: Bool = true) async
        -> RunTimelineModel
    {
        let model = RunTimelineModel(
            client: StaticEventsClient(events), runId: Self.runId.rawValue, runActive: active,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await model.refresh()
        return model
    }

    private func networkModel(_ events: [Event]) async -> RunNetworkModel {
        let model = RunNetworkModel(
            client: StaticEventsClient(
                events,
                coverage: NetworkCoverage(
                    connections: 214, inspected: 198, metadataOnly: 14, blocked: 2,
                    droppedIPv6Packets: 3)),
            runId: Self.runId.rawValue, runActive: true,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await model.refresh()
        return model
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func timelineEmpty(scheme: ColorScheme) async throws {
        let model = await timelineModel([])
        #expect(model.hasLoaded && model.rows.isEmpty)
        try render(
            RunTimelineTab(model: model, runActive: true).frame(width: 560, height: 560),
            name: "timeline-empty", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func timelineLive(scheme: ColorScheme) async throws {
        let model = await timelineModel(Self.sample)
        #expect(model.rows.count == 9)
        try render(
            RunTimelineTab(model: model, runActive: true).frame(width: 560, height: 560),
            name: "timeline-live", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func networkLive(scheme: ColorScheme) async throws {
        let model = await networkModel(Self.sample)
        #expect(model.rows.count == 7)
        #expect(model.coverage.connections == 214)
        try render(
            RunNetworkTab(model: model, runActive: true).frame(width: 960, height: 560),
            name: "network-live", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func networkBlocked(scheme: ColorScheme) async throws {
        let model = await networkModel(Self.sample)
        model.filter = .blocked
        #expect(model.rows.map(\.id) == [5])
        try render(
            RunNetworkTab(model: model, runActive: true, selection: 5)
                .frame(width: 960, height: 560),
            name: "network-blocked", scheme: scheme)
    }

    /// C64, point 13: a hovered row is highlighted and rings its place; the map keeps its view.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func networkHovered(scheme: ColorScheme) async throws {
        let model = await networkModel(Self.sample)
        try render(
            RunNetworkTab(model: model, runActive: false, hoveredRow: 5)
                .frame(width: 960, height: 560),
            name: "network-hovered", scheme: scheme)
    }

    /// D3: the Block list editor above the requests, in both network modes and both schemes.
    @Test(arguments: [("allowlist", ColorScheme.dark), ("open", ColorScheme.light)])
    func networkBlockList(mode: String, scheme: ColorScheme) async throws {
        let model = await networkModel(Self.sample)
        let settings = RunSettingsModel(
            runId: Self.runId.rawValue, projectPath: "/Users/me/project",
            client: BlockListSettingsClient(
                mode: mode, deny: ["*.tracker.example", "ads.example.com"]))
        await settings.load()
        #expect(settings.blockListCount == 2)
        try render(
            RunNetworkTab(
                model: model, runActive: true, blockList: settings, blockListOpen: true
            )
            .frame(width: 960, height: 640),
            name: "network-blocklist-\(mode)", scheme: scheme)
    }
}
