import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The Setup window's first view: no agent is picked, and
/// every step shows with no scroll in the window's default size, which fits a 13-inch screen.
/// The height is measured, not guessed, and the view is written to `.build/render/`.
@MainActor @Suite struct SetupWindowFitTests {
    /// The usable height of a 13-inch screen, less the menu bar and the Dock, about 800 pt; the
    /// window's title bar comes off it too.
    static let smallScreenHeight = 800.0
    static let titleBar = 28.0

    /// A Setup as a fresh Mac shows it: the command step with the installer's plan (three
    /// shims and the startup file's block, in a temporary home) and two agents to connect.
    private static func firstView(home: URL, defaults: UserDefaults) async throws -> SetupModel {
        let app = try await ModelFixture.model(images: [])
        let command = CommandSetup(
            program: URL(fileURLWithPath: "/app/wrapper"), home: home, shell: "zsh",
            runner: { _, _ in
                let bin = home.path + "/.aviary/bin"
                return .init(
                    status: 0,
                    output: "Would write \(bin)/claude:\n    #!/bin/sh\n    exec x\n"
                        + "Would write \(bin)/codex:\n    #!/bin/sh\n    exec x\n"
                        + "Would write \(bin)/aviary:\n    #!/bin/sh\n    exec x\n"
                        + "Would write \(home.path)/.zshrc:\n    # >>> aviary >>>\n"
                        + "    export PATH=\"$HOME/.aviary/bin:$PATH\"\n    # <<< aviary <<<\n"
                        + "Nothing was written. Run again with --yes to write.\n")
            })
        let agents = [
            SetupAgent(id: "claude-code", title: "Claude Code", slots: ["anthropic"]),
            SetupAgent(id: "codex", title: "Codex", slots: ["openai"]),
        ]
        let setup = SetupModel(
            app: app, client: nil, command: command, agents: agents, defaults: defaults)
        await setup.refresh()
        return setup
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func firstViewFitsWithoutScroll(scheme: ColorScheme) async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-fit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let defaults = MemoryDefaults()
        let setup = try await Self.firstView(home: home, defaults: defaults)
        #expect(setup.signInAgentId == nil)
        #expect(setup.commandPlan?.count == 4)
        let view = SetupWindow(model: setup, navigation: AppNavigation()).content
            .padding(Tokens.Spacing.contentPadding)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
        let host = NSHostingController(rootView: view)
        let fit = host.sizeThatFits(
            in: CGSize(width: SetupWindowSize.width, height: 100_000))
        // The first view needs no scroll in the default size, and the window fits the screen.
        #expect(fit.height <= SetupWindowSize.height)
        #expect(SetupWindowSize.height + Self.titleBar <= Self.smallScreenHeight)
        try ShellRenderTests.render(
            view, name: "setup-first-view", scheme: scheme, width: SetupWindowSize.width,
            height: SetupWindowSize.height)
    }

    /// Every step and the end fit in the default size with no scroll, and "Step 1 of 4" is one
    /// step at a time.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func everyStepFits(scheme: ColorScheme) async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-steps-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let defaults = MemoryDefaults()
        let setup = try await Self.firstView(home: home, defaults: defaults)
        for step in SetupStepID.allCases {
            try Self.check(
                SetupWindow(model: setup, navigation: AppNavigation(), at: step),
                name: "d3-setup-\(step)", scheme: scheme)
        }
        setup.skipCommand()
        setup.skipSignIn()
        setup.skipAccount()
        #expect(setup.allDone)
        try Self.check(
            SetupWindow(model: setup, navigation: AppNavigation()), name: "d3-setup-done",
            scheme: scheme)
    }

    /// The account step as a person at the default server sees it.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func theAccountStep(scheme: ColorScheme) async throws {
        let app = try await ModelFixture.model(images: [])
        app.account = AccountModel(
            client: FakeServerPolicy(), configPath: "/nowhere/config.yaml",
            defaults: MemoryDefaults(), makeSession: { _ in nil })
        await app.account?.load()
        let setup = SetupModel(app: app, client: nil, command: nil, defaults: MemoryDefaults())
        #expect(setup.accountInvite.page != nil)
        try Self.check(
            SetupWindow(model: setup, navigation: AppNavigation(), at: .account),
            name: "setup-account", scheme: scheme)
    }

    private static func check(_ window: SetupWindow, name: String, scheme: ColorScheme) throws {
        let view = window.content
            .padding(Tokens.Spacing.contentPadding)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
        let fit = NSHostingController(rootView: view).sizeThatFits(
            in: CGSize(width: SetupWindowSize.width, height: 100_000))
        #expect(fit.height <= SetupWindowSize.height)
        try ShellRenderTests.render(
            view, name: name, scheme: scheme, width: SetupWindowSize.width,
            height: SetupWindowSize.height)
    }
}

/// The daemon's answer for the default server; nothing else is asked of it.
private struct FakeServerPolicy: ServerPolicyClient {
    private struct Unused: Error {}
    func serverPolicy() async throws -> ServerPolicyReply {
        var reply = ServerPolicyReply()
        reply.address = "https://aviary.iraven.io"
        reply.addressSource = "default"
        return reply
    }
    func takeServerPolicy(_ request: TakeServerPolicyRequest) async throws -> ServerPolicyReply {
        throw Unused()
    }
    func reportFetchFailure(_ request: ReportFetchFailureRequest) async throws
        -> ServerPolicyReply
    {
        throw Unused()
    }
    func forgetServerPolicy() async throws -> ServerPolicyReply { throw Unused() }
    func readConfig(path: String) async throws -> AccountConfigFile { throw Unused() }
    func saveConfig(path: String, text: String, baseHash: String) async throws {
        throw Unused()
    }
}
