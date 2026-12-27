import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The Dashboard and the menu bar panel in the iRaven design: the page as it stands in windows
/// of 900, 1024, 1280 and 1600 points, in every state, also with words one and a half times as
/// long, in both colour schemes. The pictures go to `.build/render/` as `t5-...`; a test
/// measures that the page never takes more than the width it gets.
@MainActor @Suite struct DashboardDesignRenderTests {
    nonisolated static let windows: [CGFloat] = [900, 1024, 1280, 1600]
    nonisolated static let schemes = [ColorScheme.dark, ColorScheme.light]

    /// What a window leaves to the page beside the sidebar or its rail.
    static func pageWidth(window: CGFloat) -> CGFloat {
        window - SidebarLayout.mode(chosenOpen: true, windowWidth: window).width
    }

    /// The same words, one and a half times as long.
    nonisolated static func longer(_ text: String) -> String {
        let words = text.split(separator: " ").map { word -> String in
            guard word.count > 1, word.contains(where: \.isLetter) else { return String(word) }
            return word + String(repeating: "n", count: (word.count + 1) / 2)
        }
        return words.joined(separator: " ")
    }

    /// The full model with titles, a run of a long name and an open network.
    static func fullModel(openNetwork: Bool = false) async throws -> AppModel {
        let titles = [
            "Fix the checkout total", "Release notes", "Update the packages",
            "Rename the config keys and every place that reads them", nil,
        ]
        var runs = zip(PageFixture.fullRuns, titles).map { run, title in
            var run = run
            run.title = title
            return run
        }
        if openNetwork { runs[0].networkMode = .open }
        let model = try PageFixture.makeModel(
            runs: runs, images: [ModelFixture.readyBase, ModelFixture.projectImage],
            changes: PagesChangesClient(withChanges: [PageFixture.runWithChanges]))
        await model.refresh()
        await model.changes.refresh(runs: model.runs)
        return model
    }

    /// A model that has not asked the service yet: it starts, and nothing is known.
    static func unasked() throws -> AppModel {
        try PageFixture.makeModel(runs: [], images: [], changes: nil)
    }

    private func page(_ model: AppModel, long: Bool = false) -> some View {
        DashboardPage(
            model: model, now: { ModelFixture.now },
            words: long ? { Self.longer($0) } : { $0 }
        )
        .environment(\.avLoadingDelay, 0)
        .background(Color.av.bgWindow)
    }

    private func draw(
        _ model: AppModel, _ name: String, _ scheme: ColorScheme, window: CGFloat,
        long: Bool = false, height: CGFloat
    ) throws {
        try ShellRenderTests.render(
            page(model, long: long), name: "t5-dashboard-\(name)", scheme: scheme,
            width: Self.pageWidth(window: window), height: height)
    }

    // MARK: Pictures

    @Test(arguments: schemes, windows)
    func everyWidth(scheme: ColorScheme, window: CGFloat) async throws {
        let model = try await Self.fullModel()
        try draw(model, "full-\(Int(window))", scheme, window: window, height: 1200)
        try draw(
            model, "long-\(Int(window))", scheme, window: window, long: true, height: 1500)
    }

    /// In the window: the sidebar or its rail, the title row and the page. The root view itself
    /// goes to the newest run when it appears, so its parts stand here side by side.
    @Test(arguments: schemes, [CGFloat(900), 1280])
    func inTheWindow(scheme: ColorScheme, window: CGFloat) async throws {
        let model = try await Self.fullModel()
        let mode = SidebarLayout.mode(chosenOpen: true, windowWidth: window)
        let counts = SidebarCounts(activeRuns: 3, runsToReview: 1)
        let view = HStack(spacing: 0) {
            if mode == .full {
                SidebarView(selection: .constant(.dashboard), counts: counts, version: "0.13.0")
                    .frame(width: mode.width)
            } else {
                SidebarRail(selection: .constant(.dashboard), counts: counts)
            }
            VStack(spacing: 0) {
                ShellPanelBar(
                    sidebarShown: .constant(true),
                    lead: WindowButtons().lead(sidebarWidth: mode.width))
                page(model)
            }
        }
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "t5-window-\(Int(window))", scheme: scheme, width: window, height: 1240)
    }

    @Test(arguments: schemes)
    func states(scheme: ColorScheme) async throws {
        let first = try await ModelFixture.model(images: [ModelFixture.readyBase])
        try draw(first, "first", scheme, window: 1280, height: 860)
        try draw(first, "first-900", scheme, window: 900, height: 860)
        try draw(first, "first-long", scheme, window: 900, long: true, height: 1000)
        let noBase = try await ModelFixture.model(images: [ModelFixture.missingBase])
        try draw(noBase, "first-nobase", scheme, window: 1280, height: 860)
        var failedBase = ModelFixture.missingBase
        failedBase.status = .buildFailed
        failedBase.baseState = nil
        let failed = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns, images: [failedBase])
        try draw(failed, "failedbase", scheme, window: 1280, height: 1000)
        try draw(
            try await Self.fullModel(openNetwork: true), "opennetwork", scheme, window: 1280,
            height: 1200)
        try draw(try Self.unasked(), "loading", scheme, window: 1280, height: 1000)
        try draw(
            try await ModelFixture.model(service: .unreachable, runs: ModelFixture.sampleRuns),
            "away", scheme, window: 1280, height: 1000)
        try draw(
            try await ModelFixture.model(service: .unreachable), "away-first", scheme,
            window: 1280, height: 860)
    }

    /// The panel: every state, and with longer words.
    @Test(arguments: schemes)
    func panel(scheme: ColorScheme) async throws {
        let full = try await Self.fullModel()
        try drawPanel(full, "full", scheme)
        try drawPanel(full, "long", scheme, long: true)
        try drawPanel(try Self.unasked(), "starting", scheme)
        try drawPanel(try await ModelFixture.model(service: .unreachable), "away", scheme)
        try drawPanel(
            try await ModelFixture.model(images: [ModelFixture.missingBase]), "nobase", scheme)
    }

    private func drawPanel(
        _ model: AppModel, _ name: String, _ scheme: ColorScheme, long: Bool = false
    ) throws {
        let view = MenuBarPopover(model: model, words: long ? { Self.longer($0) } : { $0 })
        let size = NSHostingController(rootView: view)
            .sizeThatFits(in: CGSize(width: MenuBarPopover.width, height: 4000))
        #expect(Double(size.width) == MenuBarPopover.width)
        try ShellRenderTests.render(
            view, name: "t5-panel-\(name)", scheme: scheme, width: MenuBarPopover.width,
            height: size.height.rounded(.up))
    }

    // MARK: Checks

    /// The page never takes more than it gets, from the least window to a very wide one. Before,
    /// it took 1100 of 1060 points and was cut on both sides.
    @Test(arguments: [false, true])
    func takesNoMoreThanItsWidth(long: Bool) async throws {
        let model = try await Self.fullModel()
        let widths = Self.windows.map(Self.pageWidth(window:)) + [PageFixture.narrowWidth, 1780]
        for width in widths {
            let size = NSHostingController(rootView: page(model, long: long))
                .sizeThatFits(in: CGSize(width: width, height: 4000))
            #expect(size.width <= width, "the page takes \(size.width) of \(width)")
        }
    }

    @Test func columnsDropInAFixedOrder() {
        #expect(DashboardColumn.sets.count == 3)
        #expect(DashboardColumn.sets[0] == DashboardColumn.allCases)
        #expect(!DashboardColumn.sets[1].contains(.duration))
        #expect(DashboardColumn.sets[1].contains(.started))
        #expect(DashboardColumn.allCases.filter(\.isNumber) == [.duration])
        #expect(DashboardColumn.sets[2] == [.project, .agent, .state, .changes])
    }

    /// The columns fill the table's width exactly, and the project's gives way when the others
    /// need more than there is.
    @Test func columnWidths() {
        let columns = DashboardColumn.sets[2]
        let need = DashboardTableLayout.needed([900, 90, 120, 80], columns: columns)
        #expect(need == [240, 90, 120, 80] as [CGFloat])
        let short = DashboardTableLayout.needed([20, 90, 120, 80], columns: columns)
        #expect(short == [120, 90, 120, 80] as [CGFloat])
        let wide = DashboardTableLayout.shared(need, columns: columns, available: 1000)
        #expect(abs(wide.reduce(0, +) - 1000) < 0.01)
        #expect(zip(wide, need).allSatisfy { $0 >= $1 })
        let tight = DashboardTableLayout.shared(need, columns: columns, available: 500)
        #expect(tight == [210, 90, 120, 80] as [CGFloat])
    }

    @Test func contentFollowsTheService() {
        let running = ServiceState.running(daemonVersion: "1", protocolVersion: 1)
        #expect(DashboardPage.content(service: running, hasRuns: false) == .firstUse)
        #expect(DashboardPage.content(service: .starting, hasRuns: false) == .loading)
        #expect(DashboardPage.content(service: .unreachable("x"), hasRuns: false) == .away)
        // Runs that are known stay on the page, whatever the service does.
        #expect(DashboardPage.content(service: .unreachable("x"), hasRuns: true) == .runs)
        #expect(DashboardPage.content(service: .starting, hasRuns: true) == .runs)
    }

    /// The state of a run is one word; when it ended stands in the help of its row.
    @Test func stateWords() {
        #expect(DashboardPage.stateWord(ModelFixture.sampleRuns[0].state) == "Running")
        #expect(DashboardPage.stateWord(ModelFixture.sampleRuns[1].state) == "Completed")
        for state in [AviaryKit.RunState.queued, .starting, .paused, .failed, .interrupted] {
            #expect(!DashboardPage.stateWord(state).contains(" "))
        }
        let now = ModelFixture.now
        #expect(DashboardRunTable.endedText(ModelFixture.sampleRuns[0], now: now) == nil)
        #expect(
            DashboardRunTable.endedText(ModelFixture.sampleRuns[1], now: now) == "Ended 1 h ago")
    }

    /// The card of a service that is away has its "Try again" button and is no button itself.
    @Test func serviceCardTriesAgain() async throws {
        let away = MenuBarPopover(model: try await ModelFixture.model(service: .unreachable))
        let card = try #require(away.serviceCard)
        #expect(card.actionTitle == ServiceNotice.retryTitle)
        #expect(card.action != nil)
        #expect(card.open == nil)
        let running = MenuBarPopover(model: try await ModelFixture.model())
        #expect(running.serviceCard == nil)
    }

    @Test func baseSigns() {
        func sign(_ state: BaseImageState?, building: Bool = false, failed: Bool = false)
            -> PanelCard.Sign
        { MenuBarPopover.baseSign(state: state, isBuilding: building, failed: failed) }
        #expect(sign(.current) == .state("checkmark.circle", "stateRunning"))
        #expect(sign(.current, building: true) == .working)
        #expect(sign(.current, failed: true) == .state("xmark.circle", "degraded"))
        #expect(sign(.outOfDate) == .state("clock.arrow.circlepath", "relaxed"))
        #expect(sign(nil) == .state("questionmark.circle", "degraded"))
    }
}
