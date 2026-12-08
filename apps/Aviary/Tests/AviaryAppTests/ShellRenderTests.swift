import AppKit
import AviaryDesignSystem
import SwiftUI
import Testing

/// Renders the sidebar in both colour schemes to `.build/render/` (spec 16.1). It checks only
/// that each image is a non-empty PNG; looks are judged by a person. The view sources are
/// compiled into this test bundle, so no app launch is needed. The `render` helper is shared by
/// the other render tests of the app.
@MainActor @Suite struct ShellRenderTests {
    static var renderDirectory: URL {
        // .../apps/Aviary/Tests/AviaryAppTests/ShellRenderTests.swift -> repository root
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    static func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat, height: CGFloat
    ) throws {
        let framed =
            view
            .frame(width: width, height: height)
            .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == Int(width) * 2)
        try FileManager.default.createDirectory(
            at: renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebar(scheme: ColorScheme) throws {
        try Self.render(
            SidebarView(selection: .constant(.runs), activeRunCount: 2, version: "0.1.5"),
            name: "sidebar", scheme: scheme, width: 240, height: 680)
    }

    /// Plan 3.2: closed, the sidebar is a rail of tiles, 48 pt wide.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebarRail(scheme: ColorScheme) throws {
        try Self.render(
            SidebarRail(selection: .constant(.runs), activeRunCount: 2),
            name: "sidebar-rail", scheme: scheme, width: Tokens.RowHeight.sidebarRail,
            height: 680)
    }

    /// The rail beside a page under the top row, as a window too narrow for the open sidebar
    /// draws it: the rail starts below the row, clear of the window's buttons.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebarNarrowShell(scheme: ColorScheme) throws {
        let view = HStack(spacing: 0) {
            SidebarRail(selection: .constant(.images))
            Color.av.bgWindow
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ShellPanelBar(sidebarShown: .constant(true), clearsWindowButtons: true)
        }
        try Self.render(
            view, name: "sidebar-narrow-shell", scheme: scheme, width: 480, height: 400)
    }

    /// The whole window with the sidebar closed (owner's request, 6 December 2026): no rail and
    /// no icon is left, the page takes the full width.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebarClosedShell(scheme: ColorScheme) async throws {
        let navigation = AppNavigation()
        navigation.sidebarOpen = false
        let model = try await ModelFixture.model(runs: [], images: [ModelFixture.readyBase])
        let view = RootView(model: model, navigation: navigation)
        try Self.render(
            view, name: "sidebar-closed-shell", scheme: scheme, width: 1024, height: 680)
    }

    /// Ruling G2: the pages come in groups, drawn in the groups' order; Settings is pinned at
    /// the bottom, and each page has a tile colour.
    @Test func sidebarGroupsAreData() {
        #expect(SidebarGroup.ordered == [.work, .allAgents, .environment, .footer])
        #expect(SidebarGroup.work.pages == [.dashboard, .runs])
        #expect(SidebarGroup.allAgents.pages == [.review, .activity, .network, .context, .memory])
        #expect(SidebarGroup.allAgents.title == "All agents")
        #expect(SidebarGroup.environment.pages == [.images])
        #expect(SidebarGroup.footer.pages == [.settings])
        #expect(SidebarGroup.work.title == "Work")
        #expect(SidebarGroup.environment.title == "Environment")
        #expect(SidebarGroup.footer.title == nil)
        #expect(SidebarGroup.footer.isPinnedToBottom)
        #expect(SidebarPage.dashboard.tint == .violet)
        #expect(SidebarPage.runs.tint == .teal)
        #expect(SidebarPage.review.tint == .orange)
        #expect(SidebarPage.activity.tint == .pink)
        #expect(SidebarPage.network.tint == .sky)
        #expect(SidebarPage.images.tint == .blue)
        #expect(SidebarPage.settings.tint == .slate)
    }

    @Test func navigationOpensTheNewestRun() async throws {
        let model = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns, images: [ModelFixture.readyBase])
        let navigation = AppNavigation()
        #expect(navigation.page == .runs)
        #expect(navigation.selectedRunId == nil)
        navigation.page = .settings
        navigation.openNewestRun(in: model)
        #expect(navigation.page == .runs)
        #expect(navigation.selectedRunId == model.newestRunId)
        #expect(navigation.selectedRunId != nil)
        #expect(navigation.sidebarOpen == false)
        #expect(model.selectedRunID == model.newestRunId)
    }

    /// Finding F4: the two panels share one toggle, mirrored, and one set of widths.
    /// Picture 20 of the owner's review: a label is never cut. The open sidebar becomes the
    /// rail when the window cannot hold it and the page's least width, and opens again once
    /// there is room, unless the person closed it.
    @Test func sidebarModeFollowsTheWindowWidth() {
        let page = SidebarLayout.pageMinWidth
        let fits = SidebarLayout.fullWidth + 1 + page
        #expect(
            SidebarLayout.mode(chosenOpen: true, windowWidth: fits, pageMinWidth: page) == .full)
        #expect(
            SidebarLayout.mode(chosenOpen: true, windowWidth: fits - 1, pageMinWidth: page)
                == .rail)
        #expect(
            SidebarLayout.mode(chosenOpen: true, windowWidth: fits + 400, pageMinWidth: page)
                == .full)
        #expect(
            SidebarLayout.mode(chosenOpen: false, windowWidth: fits + 400, pageMinWidth: page)
                == .hidden)
        // The window's least width holds the rail and a page, so a page is never squeezed.
        #expect(SidebarLayout.windowMinWidth >= SidebarLayout.railWidth + page)
        // The Runs page keeps its run at its least width beside one side column (task G-6).
        #expect(page >= RunsLayout.leastRunWidth + 1 + Tokens.Panel.width)
        #expect(Double(SidebarLayout.fullWidth) == Tokens.Sidebar.minimumWidth)
    }

    @Test func panelsMirrorEachOther() {
        #expect(ShellSide.leading.symbol == "sidebar.left")
        #expect(ShellSide.trailing.symbol == "sidebar.right")
        #expect(ShellSide.leading.toggleLabel(shown: true) == "Hide the sidebar")
        #expect(ShellSide.trailing.toggleLabel(shown: false) == "Show the right panel")
        #expect(ShellPanelMetrics.minWidth == 220)
        #expect(ShellPanelMetrics.idealWidth == 240)
        #expect(ShellPanelMetrics.maxWidth == 300)
        #expect(AppNavigation().rightPanelShown)
        #expect(ShellSide.runList.toggleLabel(shown: true) == "Hide the run list")
        #expect(ShellSide.runList.toggleLabel(shown: false) == "Show the run list")
    }

    /// Ruling K3: the shell terminals' toggle is the bottom side of the same component, its
    /// symbol exists on this system and its help text stays "Shell terminals".
    @Test func bottomSideIsTheShellToggle() {
        #expect(ShellSide.bottom.symbol == "rectangle.bottomthird.inset.filled")
        let symbol = NSImage(
            systemSymbolName: ShellSide.bottom.symbol, accessibilityDescription: nil)
        #expect(symbol != nil)
        #expect(ShellSide.bottom.helpText(shown: false) == "Shell terminals")
        #expect(ShellSide.bottom.helpText(shown: true) == "Shell terminals")
        #expect(ShellSide.bottom.toggleLabel(shown: false) == "Show the shell terminals")
        #expect(ShellSide.leading.helpText(shown: true) == "Hide the sidebar")
    }

    /// Ruling H1: the run list opens and closes, starts shown, and the choice stays in the
    /// navigation state (as the right panel's does) across pages; the open run stays open.
    @Test func runListShownIsRemembered() async throws {
        let model = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns, images: [ModelFixture.readyBase])
        let navigation = AppNavigation()
        #expect(navigation.runListShown)
        navigation.openNewestRun(in: model)
        let open = navigation.selectedRunId
        navigation.runListShown = false
        navigation.rightPanelShown = false
        navigation.page = .settings
        navigation.page = .runs
        #expect(!navigation.runListShown)
        #expect(!navigation.rightPanelShown)
        #expect(navigation.selectedRunId == open)
        #expect(model.selectedRunID == open)
    }

    @Test func rightPanelKeepsOnlyItsOwnersContent() {
        let slot = RightPanelSlot()
        let first = UUID()
        let second = UUID()
        slot.show(AnyView(Text("one")), owner: first)
        slot.show(AnyView(Text("two")), owner: second)
        // The first page goes after the second came: the second's content stays.
        slot.clear(owner: first)
        #expect(slot.content != nil)
        slot.clear(owner: second)
        #expect(slot.content == nil)
    }

    /// The row above the Runs page with three toggles: sidebar and run list at the left end,
    /// the right panel at the right end (rulings E100 and H1).
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panelToggles(scheme: ColorScheme) throws {
        let view = ShellPanelBar(
            sidebarShown: .constant(true), runListShown: .constant(true),
            rightPanelShown: .constant(true))
        try Self.render(
            view, name: "shell-panel-toggles", scheme: scheme, width: 480,
            height: ShellPanelMetrics.barHeight)
    }

    /// On other pages the row has the sidebar's toggle only, clear of the window's buttons when
    /// the sidebar is hidden (ruling H1).
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebarToggleOnly(scheme: ColorScheme) throws {
        let view = ShellPanelBar(sidebarShown: .constant(false), clearsWindowButtons: true)
        try Self.render(
            view, name: "shell-panel-toggles-other-page", scheme: scheme, width: 480,
            height: ShellPanelMetrics.barHeight)
    }

    /// The Runs page with the run list hidden keeps the open run and its right panel.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func runsPageWithoutRunList(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns, images: [ModelFixture.readyBase])
        let view = RunsPage(
            model: model, now: { ModelFixture.now }, runListShown: .constant(false),
            rightPanelShown: .constant(true))
        try Self.render(
            view, name: "runs-without-run-list", scheme: scheme, width: 1024, height: 680)
    }

    @Test func sidebarGroups() {
        #expect(
            SidebarPage.allCases.map(\.title) == [
                "Dashboard", "Runs", "Review", "Activity", "Network", "Context", "Memory",
                "Images", "Settings",
            ])
    }
}
