import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon that gives one fixed policy and accepts every change.
private struct FitPolicyClient: RunPolicyClient {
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
}

/// A daemon that answers `events` with one fixed list.
private final class FitEventsClient: EventsClient, @unchecked Sendable {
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

/// The whole session panel with its settings read, at the panel's own width: every part must
/// lay out inside the column (the right part was once cut in the real app). It measures
/// the width the content takes when offered the column, and writes the panel, with every group
/// closed and with every group open, to `.build/render/`.
@MainActor @Suite struct RunSessionPanelFitRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    /// Long values on purpose: the model is Default, the effort has five levels and no step,
    /// and the profile and modes give the longest summaries.
    private static let policy = RunPolicyReply(
        live: true, profile: "strict", networkMode: .allowlist,
        rules: [
            RunPolicyRule(id: "base", host: "api.anthropic.com", port: 443),
            RunPolicyRule(
                id: "added", host: "a-very-long-registry-host-name.example.org", port: 443,
                addedDuringRun: true, removable: true),
        ],
        credentialSlots: ["anthropic"], filesystemMode: .isolated, changeApplyMode: .manual,
        agentPermissionMode: .ask, networkModeChangeable: true, agentModel: nil,
        agentEffort: nil,
        agentModels: ["claude-haiku-4-5-20251001", "claude-sonnet-4-6", "claude-opus-4-7"],
        agentEffortLevels: ["low", "medium", "high", "xhigh", "max"])

    private static func panel(
        open: Set<String>, tasks: [Event] = []
    ) async -> some View {
        let run = ModelFixture.sampleRuns[0]
        let feed = EventFeed(
            client: FitEventsClient(tasks), runId: run.id,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await feed.fetch()
        let settings = SessionSettingsModel(
            client: FitPolicyClient(policy: policy), runId: run.id)
        await settings.load()
        return RunSessionPanel(
            run: run, now: ModelFixture.now, feed: feed, settings: settings, openGroups: open)
    }

    /// The width the view takes when it is offered the column's width.
    private static func width(_ view: some View) -> CGFloat {
        let host = NSHostingController(
            rootView: AnyView(view.environment(\.avStaticLayout, true)))
        return host.sizeThatFits(in: CGSize(width: Tokens.Panel.width, height: 100_000)).width
    }

    private static func write(
        _ view: some View, name: String, scheme: ColorScheme, height: Double,
        width: Double = Tokens.Panel.width
    ) throws {
        let framed =
            view
            .frame(width: width, height: height, alignment: .topLeading)
            .clipped()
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
            at: renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    private static let allGroups: Set<String> = [
        BackgroundTasksSection.groupTitle, SessionSettingsView.runGroup,
        SessionSettingsView.networkGroup, SessionSettingsView.agentGroup,
    ]

    @Test func everyPartFitsTheColumn() async {
        let closed = await Self.panel(open: [])
        #expect(Self.width(closed) <= Tokens.Panel.width)
        let open = await Self.panel(open: Self.allGroups, tasks: BackgroundTasksRenderTests.events)
        #expect(Self.width(open) <= Tokens.Panel.width)
        let run = ModelFixture.sampleRuns[0]
        let bare = RunSessionPanel(run: run, now: ModelFixture.now, feed: nil, settings: nil)
        #expect(Self.width(bare) <= Tokens.Panel.width)
    }

    /// The Environment card at the top of the panel, with a
    /// long branch and a long path: both are cut in the middle and the card keeps its width.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func environmentCard(scheme: ColorScheme) async throws {
        var run = ModelFixture.sampleRuns[0]
        run.cwd = "/Users/someone/Sites/Gitlab/someone/a-long-project-name"
        let feed = EventFeed(
            client: FitEventsClient([]), runId: run.id,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await feed.fetch()
        let settings = SessionSettingsModel(
            client: FitPolicyClient(policy: Self.policy), runId: run.id)
        await settings.load()
        let view = RunSessionPanel(
            run: run, now: ModelFixture.now, feed: feed, settings: settings,
            machineName: "Owner's MacBook Pro", seedHead: .branch("main"))
        #expect(Self.width(view) <= Tokens.Panel.width)
        try Self.write(view, name: "owner-environment", scheme: scheme, height: 620)
        let long = RunSessionPanel(
            run: run, now: ModelFixture.now, feed: feed, settings: settings,
            machineName: "A very long name of a Mac in an office",
            seedHead: .branch("feature/a-very-long-branch-name-that-does-not-fit"))
        #expect(Self.width(long) <= Tokens.Panel.width)
    }

    /// The notice of a run whose requests the gateway keeps blocking, at the run page's width.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func stuckRunNotice(scheme: ColorScheme) throws {
        let run = StuckRun(
            host: "api.anthropic.com",
            reason: "placeholder sent outside the credential field of its rule", count: 4)
        let view = StuckRunNoticeLine(text: StuckRunNotice.text(run), onOpen: {})
            .padding(Tokens.Spacing.m)
        try Self.write(view, name: "owner-stuck-run", scheme: scheme, height: 80, width: 560)
    }

    /// Before the first answers the panel says nothing that it does not know.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panelWhileLoading(scheme: ColorScheme) throws {
        let run = ModelFixture.sampleRuns[0]
        let view = RunSessionPanel(
            run: run, now: ModelFixture.now,
            feed: EventFeed(client: FitEventsClient([]), runId: run.id, sleep: { _ in }),
            settings: SessionSettingsModel(
                client: FitPolicyClient(policy: Self.policy), runId: run.id),
            machineName: nil, seedHead: .branch("main"))
        try Self.write(
            view.environment(\.avLoadingDelay, 0), name: "runs-session-panel-loading",
            scheme: scheme, height: 700)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panelWithSettings(scheme: ColorScheme) async throws {
        try Self.write(
            await Self.panel(open: []), name: "runs-session-panel-fit", scheme: scheme,
            height: 900)
        try Self.write(
            await Self.panel(open: Self.allGroups, tasks: BackgroundTasksRenderTests.events),
            name: "runs-session-panel-fit-open", scheme: scheme, height: 1500)
    }
}
