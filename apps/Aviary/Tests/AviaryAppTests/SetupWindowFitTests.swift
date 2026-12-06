import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The Setup window's first view (owner's test of 6 December 2026): no agent is picked, and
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
        let suite = "aviary.render.setup-fit.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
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
}
