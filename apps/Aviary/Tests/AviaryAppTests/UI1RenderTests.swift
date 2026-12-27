import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// UI batch 1: renders the changed screens in both colour
/// schemes to `.build/render/`. It checks that each image is a non-empty PNG and the logic that
/// feeds the views; looks are judged by a person.
@MainActor @Suite struct UI1RenderTests {
    private struct EndedPolicyClient: RunPolicyClient {
        func runPolicy(runId: String) async throws -> RunPolicyReply {
            RunPolicyReply(
                live: false, profile: "standard", networkMode: .allowlist,
                rules: [RunPolicyRule(id: "base", host: "api.example.com", port: 443)],
                credentialSlots: ["anthropic"], filesystemMode: .isolated,
                changeApplyMode: .manual, agentPermissionMode: .ask, networkModeChangeable: false,
                nextStartNetworkMode: .open,
                nextStartRules: [
                    RunPolicyRule(id: "shared", host: "pypi.org"),
                    RunPolicyRule(
                        id: "read", host: "api.github.com", methods: ["GET"], paths: ["/repos/*"],
                        removable: true),
                    RunPolicyRule(
                        id: "write", host: "api.github.com", port: 443, methods: ["POST"],
                        paths: ["/gists"]),
                ])
        }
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

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat, height: CGFloat
    ) throws {
        let framed =
            view
            .frame(width: width, height: height)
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

    /// The panel of an ended run with the network changeable for the next start and
    /// every group open.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func endedRunSettings(scheme: ColorScheme) async throws {
        let settings = SessionSettingsModel(
            client: EndedPolicyClient(), runId: "r", agentId: "claude-code")
        await settings.load()
        #expect(settings.canSetNextNetwork && !settings.canSwitchNetwork)
        try render(
            SessionSettingsView(
                model: settings,
                openGroups: [
                    SessionSettingsView.runGroup, SessionSettingsView.networkGroup,
                    SessionSettingsView.agentGroup,
                ]
            )
            .padding(Tokens.Spacing.m),
            name: "ui1-session-settings-ended", scheme: scheme, width: 320, height: 900)
    }

    /// The order of the tabs: the five used in most runs come first (change 3).
    @Test func tabOrder() {
        #expect(
            TraceTab.allCases.map(\.rawValue) == [
                "Terminal", "Changes", "Timeline", "Network", "Browser", "Context", "Memory",
                "Containers", "Settings",
            ])
    }

    /// The Containers tab of a run that is not running.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func containersNotRunning(scheme: ColorScheme) async throws {
        let run = ModelFixture.sampleRuns[2]
        #expect(!Formatting.isActive(run.state))
        let model = RunContainersModel(
            client: RunContainersRenderTests.FixedContainers(rows: [], log: ""), runId: run.id,
            runActive: false)
        await model.refresh()
        try render(
            RunTracePage(
                run: run, now: ModelFixture.now, showsPanel: false, timeline: nil, network: nil,
                feed: nil, tab: .constant(.containers), containers: model),
            name: "ui1-containers-not-running", scheme: scheme, width: 1100, height: 560)
    }

    /// Every tab with nothing to show, with the tab bar in its new order.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func emptyTabs(scheme: ColorScheme) throws {
        for tab in [TraceTab.terminal, .timeline, .network, .context, .settings] {
            try render(
                RunTracePage(
                    run: ModelFixture.sampleRuns[2], now: ModelFixture.now, showsPanel: false,
                    timeline: nil, network: nil, feed: nil, tab: .constant(tab)),
                name: "ui1-tab-\(tab.rawValue.lowercased())", scheme: scheme, width: 1100,
                height: 420)
        }
    }

    /// The run list with project-first names (light mode: the softened accent and
    /// the light tint of the selected row and chip).
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func runList(scheme: ColorScheme) throws {
        let runs = ModelFixture.sampleRuns
        let column = RunListColumn(
            runs: runs, openID: runs[0].id, now: ModelFixture.now, searchText: .constant(""),
            filter: .constant(.all), chip: { _ in .none }, duration: { _ in nil },
            onSelect: { _ in }, onReview: { _ in }, onStop: { _ in },
            defaults: MemoryDefaults())
        #expect(
            RunListColumn.name(runs[0], plain: true)
                == RunNaming.name(runs[0], agent: RunsRowMapper.agentName(runs[0].agentId)))
        try render(column, name: "ui1-run-list", scheme: scheme, width: 300, height: 560)
    }

    /// The run page with its title and tab bar.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func runsPage(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        model.selectedRunID = "r-7c1e4a90"
        try render(
            RunsPage(model: model, now: { ModelFixture.now }), name: "ui1-runs-page",
            scheme: scheme, width: 1400, height: 640)
    }
}
