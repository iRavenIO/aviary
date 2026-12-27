import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Renders of the first-test fixes in both colour schemes to `.build/render/`: the last
/// step of Setup with "Open Aviary", the raven at 64 pt on a 2x image, the notice of a full apply
/// and the Review page row that keeps Undo. Looks are judged by a person.
@MainActor @Suite struct FirstTestFixesRenderTests {
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func setupLastStep(scheme: ColorScheme) async throws {
        let app = try await ModelFixture.model(images: [ModelFixture.readyBase])
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: SetupModel.commandSkippedKey)
        defaults.set(true, forKey: SetupModel.signInSkippedKey)
        defaults.set(true, forKey: SetupModel.accountSkippedKey)
        let setup = SetupModel(app: app, client: nil, command: nil, defaults: defaults)
        #expect(setup.allDone)
        try ShellRenderTests.render(
            SetupWindow(model: setup, navigation: AppNavigation()).content
                .padding(Tokens.Spacing.contentPadding)
                .background(Color.av.bgWindow),
            name: "setup-last-step", scheme: scheme, width: 560, height: 720)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func ravenSizes(scheme: ColorScheme) throws {
        let view = HStack(spacing: Tokens.Spacing.l) {
            RavenMark().frame(width: 64, height: 64)
            RavenMark().frame(width: 32, height: 32)
            RavenMark().frame(width: 16, height: 16)
        }
        .padding(Tokens.Spacing.l)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "raven-sizes", scheme: scheme, width: 200, height: 112)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func appliedNotice(scheme: ColorScheme) throws {
        let notice = AppliedNotice(
            runId: "r-7c1e4a90", project: "notes-api", count: 2, applyId: "ap1")
        let view = VStack(spacing: Tokens.Spacing.m) {
            AppliedNoticeCard(notice: notice, onUndo: {}, onOpenReview: {})
            AppliedNoticeCard(
                notice: notice, failure: AppliedUndo.failedSentence, onUndo: {},
                onOpenReview: {})
            AppliedNoticeCard(
                notice: AppliedNotice(runId: "r1", project: nil, count: 1, applyId: nil),
                onUndo: {}, onOpenReview: {})
        }
        .padding(Tokens.Spacing.l)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "applied-notice", scheme: scheme, width: 760, height: 320)
        #expect(notice.text == "Applied 2 files to notes-api.")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func reviewRowKeepsUndo(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let runs = PageFixture.fullRuns
        let items = [
            ReviewListItem(run: runs[3], changeSetId: "cs1", changeCount: 4, state: .pending),
            ReviewListItem(
                run: runs[4], changeSetId: "cs2", changeCount: 2, state: .applied,
                addedLines: 12, removedLines: 3, undoableApplyId: "ap1"),
        ]
        let list = ReviewListModel(client: nil, items: items, loaded: true)
        try ShellRenderTests.render(
            ReviewPage(model: model, list: list, now: { ModelFixture.now }),
            name: "review-row-undo", scheme: scheme, width: 1040, height: 700)
    }

    /// The "Connect agents" step with two agents, before either is connected.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func setupConnectAgents(scheme: ColorScheme) async throws {
        let app = try await ModelFixture.model(images: [])
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: SetupModel.commandSkippedKey)
        let agents = [
            SetupAgent(id: "claude-code", title: "Claude Code", slots: ["anthropic"]),
            SetupAgent(id: "codex", title: "Codex", slots: ["openai"]),
        ]
        let setup = SetupModel(
            app: app, client: nil, command: nil, agents: agents, defaults: defaults)
        #expect(setup.agents.count == 2)
        #expect(setup.steps.map(\.id) == [.service, .command, .signIn, .account])
        try ShellRenderTests.render(
            SetupWindow(model: setup, navigation: AppNavigation()).content
                .padding(Tokens.Spacing.contentPadding)
                .background(Color.av.bgWindow),
            name: "setup-connect-agents", scheme: scheme, width: 560, height: 900)
    }

    /// Each tab of Settings.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func settingsTabs(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(configFileExists: true)
        let defaults = MemoryDefaults()
        for tab in SettingsTab.allCases {
            try ShellRenderTests.render(
                SettingsPage(
                    model: model, loginItem: FakeLoginItem(), defaults: defaults, tab: tab),
                name: "settings-tab-\(tab.rawValue)", scheme: scheme, width: 900, height: 900)
            try D3PagesRenderTests.drawStates(
                SettingsPage(
                    model: model, loginItem: FakeLoginItem(), defaults: defaults, tab: tab),
                "settings-tab-\(tab.rawValue)", scheme, height: 1500)
        }
    }
}
