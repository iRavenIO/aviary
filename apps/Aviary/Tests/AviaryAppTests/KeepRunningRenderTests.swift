import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

private struct RenderKeepClient: KeepRunningClient {
    var locked = false
    func runSettings(runId: String) async throws -> RunSettingsReply {
        var row = RunSettingRow(key: RunSettingKey.keepRunning.rawValue)
        row.locked = locked
        return RunSettingsReply(runId: runId, rows: [row])
    }
    func setKeepRunning(runId: String, on: Bool, rule: RestartRule?) async throws -> RunSummary {
        throw AviaryError(.internal, message: "not used")
    }
    func stopRun(_ runId: String) async throws -> RunSummary {
        throw AviaryError(.internal, message: "not used")
    }
}

/// The "Keep running" card, the list mark and the New Run rows, in both
/// colour schemes, to `.build/render/`. Looks are judged by a person.
@MainActor @Suite struct KeepRunningRenderTests {
    private static func run(
        _ state: AviaryKit.RunState, keep: Bool, title: String? = nil
    ) -> RunSummary {
        RunSummary(
            id: "r1", projectId: "p", agentId: "claude-code", state: state,
            cwd: "/Users/a/project", profile: "standard", title: title, keepRunning: keep,
            restartRule: .afterRestart)
    }

    private func draw(_ view: some View, name: String, scheme: ColorScheme, height: CGFloat)
        throws
    {
        try ShellRenderTests.render(
            view.padding(Tokens.Spacing.m)
                .background(Color.av.bgWindow)
                .environment(\.avStaticLayout, true),
            name: name, scheme: scheme, width: 320, height: height)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func cards(scheme: ColorScheme) async throws {
        let off = KeepRunningModel(client: RenderKeepClient(), run: Self.run(.running, keep: false))
        let on = KeepRunningModel(client: RenderKeepClient(), run: Self.run(.running, keep: true))
        let locked = KeepRunningModel(
            client: RenderKeepClient(locked: true), run: Self.run(.running, keep: false))
        await locked.load()
        let waiting = KeepRunningModel(
            client: RenderKeepClient(), run: Self.run(.interrupted, keep: true))
        for (name, model, height) in [
            ("off", off, 140.0), ("on", on, 520), ("locked", locked, 160),
            ("waiting", waiting, 180),
        ] {
            try draw(
                KeepRunningGroup(model: model), name: "keep-running-\(name)", scheme: scheme,
                height: height)
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func listMark(scheme: ColorScheme) throws {
        try draw(
            VStack(spacing: Tokens.Spacing.s) {
                RunCompactRow(run: Self.run(.running, keep: true), now: Date(), selected: false)
                RunCompactRow(run: Self.run(.running, keep: false), now: Date(), selected: false)
            },
            name: "keep-running-list", scheme: scheme, height: 160)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func newRun(scheme: ColorScheme) throws {
        var choice = NewRunChoice(folder: "/Users/a/project", agentId: "claude-code")
        choice.keepRunning = true
        try ShellRenderTests.render(
            NewRunSheet(
                agents: [NewRunAgent(id: "claude-code", title: "Claude Code")], choice: choice,
                moreShown: true, onStart: { _ in }, onCancel: {}
            )
            .environment(\.avStaticLayout, true),
            name: "keep-running-newrun", scheme: scheme, width: 560, height: 900)
    }
}
