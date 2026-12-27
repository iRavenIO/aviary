import AppKit
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

@testable import AviaryAppCore

/// Each feature that a policy closes to off: the words and who closed it, and nothing to press.
/// The pictures are written to `.build/shots/closed/`.
@MainActor @Suite struct ClosedRenderTests {
    enum Screen: String, CaseIterable, Sendable {
        case browserSettings, browserTab, desktop, memory, goldenImages, containerImages,
            containersTab, mcpWay, contextFiles
    }

    static let directory = ShellRenderTests.renderDirectory.deletingLastPathComponent()
        .appendingPathComponent("shots/closed", isDirectory: true)

    static let closed = ClosedKeys(
        ConfigKeysReply(
            rows: ClosedKeys.Feature.allCases.map { feature in
                ConfigKeyRow(
                    path: "features." + feature.rawValue, title: feature.rawValue,
                    group: "Features", help: "", value: "false", source: .policy, locked: true,
                    policyId: "example", policyVersion: 4)
            }))

    private func draw(
        _ view: some View, _ name: String, _ scheme: ColorScheme, _ height: CGFloat,
        under closed: ClosedKeys = ClosedRenderTests.closed
    ) throws {
        let file = "closed-\(name)"
        let ending = "-\(scheme == .dark ? "dark" : "light").png"
        try RunPicture.write(
            view.environment(\.closedKeys, closed), name: file, scheme: scheme,
            size: CGSize(width: 900, height: height))
        try FileManager.default.createDirectory(
            at: Self.directory, withIntermediateDirectories: true)
        let kept = Self.directory.appendingPathComponent(name + ending)
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.moveItem(
            at: ShellRenderTests.renderDirectory.appendingPathComponent(file + ending), to: kept)
    }

    /// The network mode, the host list and the permissions closed: no picker, no host field.
    @Test(arguments: [ColorScheme.light, ColorScheme.dark])
    func sessionPanel(scheme: ColorScheme) async throws {
        let closed = ClosedKeys(
            ConfigKeysReply(
                rows: [
                    (NewRunChoice.Key.network, "blocked"), (NewRunChoice.Key.allow, "[]"),
                    (RunSettingKey.agentPermissions.rawValue, "false"),
                ].map { path, value in
                    ConfigKeyRow(
                        path: path, title: path, group: "Run", help: "", value: value,
                        source: .policy, locked: true, policyId: "example", policyVersion: 4)
                }))
        let policy = RunPolicyReply(
            live: true, profile: "standard", networkMode: .blocked, rules: [],
            credentialSlots: [], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, networkModeChangeable: true)
        #expect(!SessionSettingsView.canAddHosts(policy, closed: closed))
        #expect(SessionSettingsView.canAddHosts(policy, closed: ClosedKeys()))
        let settings = SessionSettingsModel(
            client: LivePolicyClient(policy: policy, liveAsked: nil, liveRefusal: nil),
            runId: "r", agentId: "claude-code", startPermissionMode: .ask,
            permissionMode: .default)
        await settings.load()
        try draw(
            SessionSettingsView(
                model: settings,
                openGroups: [SessionSettingsView.networkGroup, SessionSettingsView.agentGroup]
            )
            .environment(\.closedKeys, closed)
            .environment(\.avStaticLayout, true),
            "sessionPanel", scheme, 700, under: closed)
    }

    @Test(arguments: Screen.allCases, [ColorScheme.light, ColorScheme.dark])
    func closedToOff(screen: Screen, scheme: ColorScheme) async throws {
        let name = screen.rawValue
        switch screen {
        case .browserSettings:
            let model = BrowserSignInsModel(
                client: BrowserRenderTests.FakeBrowser(
                    state: BrowserRenderTests.baseState(), jpeg: Data()))
            await model.refresh()
            try draw(BrowserSection(model: model).padding(24), name, scheme, 620)
        case .browserTab:
            let model = RunBrowserModel(
                client: BrowserRenderTests.FakeBrowser(
                    state: BrowserRenderTests.baseState(), jpeg: Data()), runId: "run",
                runActive: true)
            try draw(RunBrowserTab(model: model, runActive: true), name, scheme, 240)
        case .desktop:
            let home = NSTemporaryDirectory() + "av-closed-" + UUID().uuidString
            defer { try? FileManager.default.removeItem(atPath: home) }
            try FileManager.default.createDirectory(
                atPath: home, withIntermediateDirectories: true)
            let model = ClaudeDesktopModel(
                setup: DesktopSSHSetup(home: home),
                client: ClaudeDesktopRenderTests.FakeDesktop(), executable: "/bin/sh")
            await model.refresh()
            try draw(
                ClaudeDesktopSection(model: model, runs: [], stop: { _ in }).padding(24), name,
                scheme, 620)
        case .memory:
            let model = MemoryPageModel(client: MemoryRenderTests.client())
            await model.refresh()
            try draw(MemoryPage(model: model), name, scheme, 1200)
        case .goldenImages:
            let model = try await ModelFixture.model(
                images: [ModelFixture.readyBase, ModelFixture.projectImage])
            try draw(ImagesPage(model: model, tab: .vm), name, scheme, 1200)
        case .containerImages:
            let model = try await ModelFixture.model(images: [ModelFixture.readyBase])
            let cache = ContainerImagesModel(client: nil)
            cache.setPreview(
                ContainerImagesReply(
                    images: [
                        ContainerImage(
                            repository: "library/postgres", tag: "16",
                            digest: "sha256:" + String(repeating: "4f", count: 32),
                            sizeBytes: 438_000_000, lastUsed: 1_765_700_000_000_000)
                    ], totalBytes: 438_000_000))
            try draw(
                ImagesPage(model: model, tab: .container, containers: cache), name, scheme, 900)
        case .containersTab:
            let model = RunContainersModel(
                client: RunContainersRenderTests.FixedContainers(rows: [], log: ""), runId: "run",
                runActive: true)
            try draw(
                RunContainersTab(model: model, runActive: true, now: Date()), name, scheme, 240)
        case .contextFiles:
            let model = ContextFilesModel(runId: "run", client: FilesDaemon())
            try draw(RunContextFiles(model: model).padding(16), name, scheme, 160)
        case .mcpWay:
            var line = McpServerLine(
                id: "project/git", name: "git", source: .project, kindText: "stdio", way: .off,
                hostsText: nil, hasSecret: false, notes: [], visibleToAgent: [])
            line.closed = ClosedKey(value: "Off", by: "Set by policy example, version 4")
            try draw(
                McpServerRowView(line: line, saving: false, disabled: false) { _ in }.padding(24),
                name, scheme, 160)
        }
    }
}
