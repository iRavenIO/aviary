import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The Dashboard, the Review list and Settings in the iRaven design, as they stand in windows of
/// 900, 1024, 1280 and 1600 points and in the narrowest page, in both colour schemes. The narrowest
/// page is about two thirds as wide as that of a 900 point window, so it also stands for words one
/// and a half times as long. The pictures go to `.build/render/` as `d3-...`.
@MainActor @Suite struct D3PagesRenderTests {
    nonisolated static let schemes = [ColorScheme.dark, ColorScheme.light]

    /// The home folder of `PageFixture`.
    nonisolated static let home = URL(fileURLWithPath: "/Users/preview-fixture", isDirectory: true)

    /// Draws `view` in the four windows and in the narrowest page.
    static func everyWidth<V: View>(
        _ view: V, _ name: String, _ scheme: ColorScheme, height: CGFloat
    ) throws {
        for window in DashboardDesignRenderTests.windows {
            try draw(
                view, "\(name)-\(Int(window))", scheme,
                width: DashboardDesignRenderTests.pageWidth(window: window), height: height)
        }
        try draw(view, "\(name)-narrow", scheme, width: PageFixture.narrowWidth, height: height)
    }

    static func draw<V: View>(
        _ view: V, _ name: String, _ scheme: ColorScheme, width: CGFloat, height: CGFloat
    ) throws {
        try ShellRenderTests.render(
            view.environment(\.avLoadingDelay, 0).background(Color.av.bgWindow),
            name: "d3-\(name)", scheme: scheme, width: width, height: height)
        // A page taller than its picture takes its scroll view, which an image cannot draw.
        let file = ShellRenderTests.renderDirectory.appendingPathComponent(
            "d3-\(name)-\(scheme == .dark ? "dark" : "light").png")
        let picture = try #require(NSBitmapImageRep(data: Data(contentsOf: file)))
        let colours = Set(
            stride(from: 0, to: picture.pixelsWide, by: 6).flatMap { x in
                stride(from: 40, to: 240, by: 10).map {
                    picture.colorAt(x: x, y: $0)?.description ?? ""
                }
            })
        #expect(colours.count > 1, "\(name) is taller than its picture")
    }

    /// Draws one state in the page of a 1280 point window and in the narrowest page.
    static func drawStates<V: View>(
        _ view: V, _ name: String, _ scheme: ColorScheme, height: CGFloat = 640
    ) throws {
        try draw(
            view, "\(name)-1280", scheme,
            width: DashboardDesignRenderTests.pageWidth(window: 1280), height: height)
        try draw(view, "\(name)-narrow", scheme, width: PageFixture.narrowWidth, height: height)
    }

    /// Runs with the ids the daemon makes, two of them of projects with the same name.
    static var reviewItems: [ReviewListItem] {
        func item(
            _ id: String, _ project: String, _ agent: String, _ title: String?, _ count: Int,
            _ state: ReviewListState, ago: Double, undo: String? = nil
        ) -> ReviewListItem {
            ReviewListItem(
                run: RunSummary(
                    id: id, projectId: project, agentId: agent, state: .completed,
                    startedAt: ModelFixture.ago(ago + 900), endedAt: ModelFixture.ago(ago),
                    cwd: "/Users/preview-fixture/Sites/\(project)", profile: "standard",
                    title: title),
                changeSetId: "cs-\(id)", changeCount: count, state: state, addedLines: count * 21,
                removedLines: count * 4, undoableApplyId: undo)
        }
        return [
            item(
                "r1", "pet-shop-0346a5", "claude-code", "Filter the list of pets", 7, .pending,
                ago: 92_000),
            item(
                "r2", "tools-07f023", "codex",
                "Tidy the scripts and every place that calls one of them", 1, .partial, ago: 270_000
            ),
            item("r3", "tools-9ac410", "codex", nil, 12, .pending, ago: 1_200),
            item(
                "r4", "website-a5e780", "claude-code", "New start page", 5, .applied, ago: 400_000,
                undo: "ap1"),
            item(
                "r5", "notes-api-ef0eb5", "claude-code", "Move to the new schema", 3, .discarded,
                ago: 500_000),
        ]
    }

    static var liveItem: ReviewListItem {
        ReviewListItem(
            run: RunSummary(
                id: "r9", projectId: "pet-shop-0346a5", agentId: "claude-code", state: .running,
                startedAt: ModelFixture.ago(1_800),
                cwd: "/Users/preview-fixture/Sites/pet-shop", profile: "standard",
                title: "Search and prices"),
            changeSetId: "live", changeCount: 4, state: .pending, addedLines: 61, removedLines: 3,
            isLive: true, liveTurn: 2)
    }

    static func review(_ model: AppModel, _ list: ReviewListModel) -> ReviewPage {
        ReviewPage(model: model, list: list, now: { ModelFixture.now })
    }

    @Test(arguments: schemes)
    func reviewList(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let full = ReviewListModel(
            client: nil, items: Self.reviewItems, live: [Self.liveItem], loaded: true)
        try Self.everyWidth(Self.review(model, full), "review", scheme, height: 800)
        let states: [(String, ReviewListModel)] = [
            ("empty", ReviewListModel(client: nil, loaded: true)),
            ("loading", ReviewListModel(client: nil, loaded: false)),
        ]
        for (name, list) in states {
            try Self.draw(
                Self.review(model, list), "review-\(name)", scheme, width: 1060, height: 560)
        }
    }

    /// The daemon answers for no run: the page says so and not that there is nothing to review.
    @Test(arguments: schemes)
    func reviewFailed(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let list = ReviewListModel(client: RefusingChangesClient())
        await list.refresh(runs: model.runs)
        #expect(list.errorLine != nil && list.items.isEmpty)
        try Self.draw(
            Self.review(model, list), "review-failed", scheme, width: 1060, height: 560)
    }

    static func settings(
        _ model: AppModel, _ tab: SettingsTab, _ defaults: UserDefaults
    ) -> SettingsPage {
        SettingsPage(
            model: model, loginItem: FakeLoginItem(), defaults: defaults, tab: tab, home: home)
    }

    @Test(arguments: schemes)
    func settingsGeneral(scheme: ColorScheme) async throws {
        let defaults = MemoryDefaults()
        let model = try await PageFixture.fullModel()
        try Self.everyWidth(
            Self.settings(model, .general, defaults), "settings", scheme, height: 1300)
        let away = try await ModelFixture.model(service: .unreachable)
        try Self.draw(
            Self.settings(away, .general, defaults), "settings-away", scheme, width: 1060,
            height: 1300)
        try Self.draw(
            Self.settings(model, .network, defaults), "settings-network", scheme, width: 1060,
            height: 1300)
    }

    /// No page takes more width than it gets.
    @Test func noPageIsWiderThanItsPlace() async throws {
        let defaults = MemoryDefaults()
        let model = try await PageFixture.fullModel()
        let list = ReviewListModel(
            client: nil, items: Self.reviewItems, live: [Self.liveItem], loaded: true)
        for width in [PageFixture.narrowWidth, 852, 1060] {
            let room = CGSize(width: width, height: 4000)
            let review = NSHostingController(rootView: Self.review(model, list))
            #expect(review.sizeThatFits(in: room).width <= width)
            for tab in SettingsTab.allCases {
                let page = NSHostingController(rootView: Self.settings(model, tab, defaults))
                #expect(page.sizeThatFits(in: room).width <= width, "\(tab) in \(width)")
            }
        }
    }
}

/// A daemon that answers for no run.
private struct RefusingChangesClient: ChangesClient {
    private struct Refused: Error {}
    func changeSets(runId: String) async throws -> [ChangeSetSummary] { throw Refused() }
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage { throw Refused() }
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult { throw Refused() }
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary { throw Refused() }
    func undo(_ request: ApplyRef) async throws -> ApplyResult { throw Refused() }
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply { throw Refused() }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult { throw Refused() }
}
