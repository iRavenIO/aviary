import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The long values of the pictures.
private enum GrowthValues {
    static let longModel = "vendor-experimental-reasoning-model-with-a-very-long-name-202612"
    static let longServer =
        "an-mcp-server-with-a-very-long-name-that-never-ends-in-the-context-tab"
}

/// A daemon that gives one fixed policy and accepts every change.
private struct GrowthPolicyClient: RunPolicyClient {
    let policy: RunPolicyReply
    func runPolicy(runId: String) async throws -> RunPolicyReply { policy }
    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply {
        AllowRuleReply(runId: runId, ruleId: ruleId, file: "f")
    }
    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
        RemoveRuleReply(runId: runId, ruleId: ruleId)
    }
    func setNetworkMode(runId: String, mode: NetworkMode) async throws -> SetNetworkModeReply {
        SetNetworkModeReply(runId: runId, mode: mode)
    }
    func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
        -> SetAgentPermissionsReply
    { SetAgentPermissionsReply(runId: runId, mode: mode) }
    func setAgentModel(runId: String, model: String?, effort: String?) async throws
        -> SetAgentModelReply
    { SetAgentModelReply(runId: runId, model: model, effort: effort) }
}

/// A daemon for the Settings and Context tabs: rows with long values.
private final class GrowthSettingsClient: RunSettingsClient, @unchecked Sendable {
    func runSettings(runId: String) async throws -> RunSettingsReply {
        RunSettingsReply(
            runId: runId,
            rows: [
                RunSettingRow(
                    key: "run.agent.model", value: GrowthValues.longModel,
                    level: .project, savable: true),
                RunSettingRow(
                    key: "run.context.size", value: "auto", level: .default, savable: true,
                    limits: RunSettingLimits(
                        minimum: 100_000, maximum: 1_000_000, choices: ["auto"])),
                RunSettingRow(
                    key: "run.context.warnAt", value: "70", level: .global, savable: true,
                    limits: RunSettingLimits(minimum: 50, maximum: 95)),
                RunSettingRow(
                    key: "run.context.actAt", value: "90", level: .default, savable: true,
                    limits: RunSettingLimits(minimum: 60, maximum: 99)),
                RunSettingRow(
                    key: "run.agent.mcp.allow",
                    values: [GrowthValues.longServer, "github"], level: .project,
                    savable: true),
            ])
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        throw CancellationError()
    }
}

/// A daemon that answers `events` with one fixed list.
private final class GrowthEventsClient: EventsClient, @unchecked Sendable {
    let list: [Event]
    init(_ list: [Event]) { self.list = list }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        EventsPage(events: list, lastId: list.last?.id ?? 0, hasMore: false, state: .running)
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        NetworkCoverage(
            connections: 1, inspected: 1, metadataOnly: 0, blocked: 0, droppedIPv6Packets: 0)
    }
}

/// Tasks G-1, G-3 and G-5 of the premium plan: the run page with a very long model id and long
/// context values, at the window's least size and at a wide one, in both colour schemes, with
/// the open sidebar beside it, to `.build/render/`. The session panel keeps its width and the
/// run's tab takes the rest. Looks are judged by a person; the fit is checked here.
@MainActor @Suite struct RunPageGrowthRenderTests {
    static let longModel = GrowthValues.longModel
    static let longServer = GrowthValues.longServer
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    static let minimum = CGSize(
        width: Tokens.Window.minimumWidth, height: Tokens.Window.minimumHeight)
    static let wide = CGSize(width: 1600, height: 1000)
    /// The open sidebar as the app draws it, with its separator.
    static let sidebar = SidebarLayout.fullWidth + 1

    private static func context(_ id: Int, tokens: Int64, sizes: Bool) -> Event {
        var attrs: [String: RecordJSON] = [
            "model": .string(longModel), TraceKeys.contextWindow: .int(1_000_000),
            TraceKeys.contextTokens: .int(tokens), TraceKeys.outputTokens: .int(1_200),
            TraceKeys.inputTokens: .int(tokens),
        ]
        if sizes {
            attrs[TraceKeys.systemPromptBytes] = .int(42_000)
            attrs[TraceKeys.toolDefsBytes] = .int(38_000)
            attrs[TraceKeys.mcpToolDefsBytes] = .int(12_000)
            attrs[TraceKeys.userTextBytes] = .int(4_500)
            attrs[TraceKeys.agentTextBytes] = .int(16_000)
            attrs[TraceKeys.toolCallsBytes] = .int(9_000)
            attrs[TraceKeys.toolResultsBytes] = .int(210_000)
            attrs[TraceKeys.remindersBytes] = .int(3_000)
            attrs[TraceKeys.otherBytes] = .int(0)
            attrs[TraceKeys.mcpServers] = .array([
                .object(["server": .string(longServer), "tools": .int(26), "bytes": .int(9_000)]),
                .object(["server": .string("github"), "tools": .int(5), "bytes": .int(3_000)]),
            ])
        }
        return Event(
            runId: rawRunId, id: id, ts: ModelFixture.ago(Double(4_000 - id * 10)),
            kind: .context, source: .hostGateway, trust: .host, summary: "Context", status: .ok,
            attrs: .object(attrs))
    }

    private static var events: [Event] {
        (2..<30).map { context($0, tokens: Int64(30_000 + $0 * 9_000), sizes: $0 == 29) }
    }

    /// The page as the window draws it with the sidebar open: the sidebar, then the Runs page
    /// with the run list, the run's tab and the session panel.
    /// With `inline` false the page is laid out as the app does it (task G-6): the session panel
    /// goes into the Runs page's right panel and the run list is open beside it.
    private func window(tab: TraceTab, inline: Bool = true) async throws -> some View {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        let run = try #require(model.visibleRuns.first)
        model.selectedRunID = run.id
        let client = GrowthEventsClient(Self.events)
        let feed = EventFeed(
            client: client, runId: run.id,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await feed.fetch()
        let policy = RunPolicyReply(
            live: true, profile: "standard", networkMode: .allowlist,
            rules: [RunPolicyRule(id: "base", host: "api.example.com", port: 443)],
            credentialSlots: ["anthropic"], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, networkModeChangeable: true, agentModel: Self.longModel,
            agentEffort: "high",
            agentModels: ["claude-haiku-4-5-20251001", "claude-sonnet-4-6", "claude-opus-4-7"],
            agentEffortLevels: ["low", "medium", "high"])
        let settings = SessionSettingsModel(
            client: GrowthPolicyClient(policy: policy), runId: run.id, catalog: nil)
        await settings.load()
        let settingsTab = RunSettingsModel(
            runId: run.id, projectPath: "/Users/someone/Projects/app",
            client: GrowthSettingsClient())
        await settingsTab.load()
        let page = RunsPage(
            model: model, now: { ModelFixture.now }, runListShown: .constant(true),
            rightPanelShown: .constant(!inline),
            traceBuilder: { run in
                RunTracePage(
                    run: run, now: ModelFixture.now, showsPanel: inline,
                    timeline: RunTimelineModel(sharing: feed, runActive: true),
                    network: RunNetworkModel(client: client, sharing: feed, runActive: true),
                    feed: feed, settings: settings, tab: .constant(tab),
                    settingsTab: settingsTab)
            })
        return HStack(spacing: 0) {
            SidebarView(selection: .constant(.runs), activeRunCount: 1)
                .frame(width: Tokens.Sidebar.width)
            page
        }
    }

    @discardableResult
    private func render(_ view: some View, name: String, scheme: ColorScheme, size: CGSize)
        async throws -> NSView
    {
        // An AppKit host, not `ImageRenderer`: the scroll views of the page draw only there,
        // and the static layout of the other pictures would let the tab bar push the page wide.
        let host = NSHostingView(
            rootView: view.frame(width: size.width, height: size.height)
                .environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        // The run's page puts its session panel into the right panel on its first change; a
        // few turns of the main actor let that land before the picture is taken.
        for _ in 0..<5 { await Task.yield() }
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide >= Int(size.width))
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
        return host
    }

    /// The scroll views of a view tree.
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        let own = (view as? NSScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { scrollViews(in: $0) }
    }

    /// Task G-6: at the least window with the run list and the right panel both asked for, the
    /// side opened last stays and the run keeps its least width; a wide window keeps both.
    @Test func runKeepsItsLeastWidthWithBothSides() {
        let row = Self.minimum.width - Self.sidebar - 2 * Tokens.Spacing.contentPadding
        for keep in [ShellSide.runList, .trailing] {
            let shown = RunsLayout.shownSides(width: row, list: true, panel: true, keep: keep)
            #expect(shown.list != shown.panel)
            #expect(shown.list == (keep == .runList))
            let sides =
                (shown.list ? RunsLayout.listWidth(row: row, panel: shown.panel) + 1 : 0)
                + (shown.panel ? Tokens.Panel.width + 1 : 0)
            #expect(row - sides >= RunsLayout.leastRunWidth)
        }
        let wideRow = Self.wide.width - Self.sidebar - 2 * Tokens.Spacing.contentPadding
        let wide = RunsLayout.shownSides(width: wideRow, list: true, panel: true, keep: .trailing)
        #expect(wide.list && wide.panel)
        let one = RunsLayout.shownSides(width: row, list: true, panel: false, keep: .trailing)
        #expect(one.list && !one.panel)
    }

    /// Task G-6: the picture of the run page at 1024 by 680 with the run list and the right
    /// panel both asked for. No tall scroll view of the page scrolls sideways.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func bothSidesAtTheLeastSize(scheme: ColorScheme) async throws {
        let host = try await render(
            try await window(tab: .context, inline: false),
            name: "run-page-growth-both-sides-1024", scheme: scheme, size: Self.minimum)
        for scroll in scrollViews(in: host) where scroll.frame.height > 120 {
            let document = scroll.documentView?.frame.width ?? 0
            #expect(
                document <= scroll.contentView.bounds.width + 1,
                "a scroll view \(scroll.frame) is \(document) wide")
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func contextAtTheLeastSize(scheme: ColorScheme) async throws {
        try await render(
            try await window(tab: .context), name: "run-page-growth-context-1024",
            scheme: scheme, size: Self.minimum)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func contextWide(scheme: ColorScheme) async throws {
        try await render(
            try await window(tab: .context), name: "run-page-growth-context-1600",
            scheme: scheme, size: Self.wide)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func settingsAtTheLeastSize(scheme: ColorScheme) async throws {
        try await render(
            try await window(tab: .settings), name: "run-page-growth-settings-1024",
            scheme: scheme, size: Self.minimum)
    }

    /// Task G-3: the window's content never asks for more than the least window, whatever the
    /// model's id and the context's values hold.
    @Test(arguments: [TraceTab.context, TraceTab.settings, TraceTab.timeline])
    func pageFitsTheLeastWindow(tab: TraceTab) async throws {
        let host = NSHostingController(rootView: try await window(tab: tab))
        let fits = host.sizeThatFits(in: Self.minimum)
        let least = host.sizeThatFits(in: CGSize(width: 0, height: Self.minimum.height))
        #expect(max(fits.width, least.width) <= Self.minimum.width, "\(tab) is too wide")
    }
}
