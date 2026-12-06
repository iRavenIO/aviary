import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Renders the Dashboard in both colour schemes to `.build/render/`: no base image, ready with
/// two active runs, the service unreachable, and (ruling G4) an empty and a full model, each also
/// at the narrowest width the page column gets; (ruling H4) the full model in a wide window and
/// in the smallest window, and twenty runs in a tall and a short window.
@MainActor @Suite struct DashboardRenderTests {
    private func render(
        _ model: AppModel, name: String, scheme: ColorScheme, width: CGFloat = 1040,
        height: CGFloat = 800
    ) throws {
        try ShellRenderTests.render(
            DashboardPage(model: model, now: { ModelFixture.now }), name: name, scheme: scheme,
            width: width, height: height)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func noBase(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(images: [ModelFixture.missingBase])
        try render(model, name: "dashboard-nobase", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func ready(scheme: ColorScheme) async throws {
        var second = ModelFixture.sampleRuns[0]
        second.id = "r-2b8d5e61"
        second.projectId = "notes-api"
        second.state = .starting
        second.startedAt = ModelFixture.ago(20)
        let model = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns + [second],
            images: [ModelFixture.readyBase, ModelFixture.projectImage])
        #expect(model.activeRunCount == 2)
        try render(model, name: "dashboard-ready", scheme: scheme, height: 1200)
    }

    /// Ruling K2: the base image card while the app builds a missing base by itself.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func baseBuildingByItself(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            service: .buildingByItself(ModelFixture.buildLines),
            images: [ModelFixture.notBuiltBase])
        #expect(model.baseState == .building)
        try render(model, name: "dashboard-base-auto", scheme: scheme)
        await model.shutdown()
    }

    /// Ruling K2: the base image card when the base is out of date.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func baseOutOfDate(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            service: .refused("Less than 20 GB would be free after the build."),
            images: [ModelFixture.outOfDateBase])
        #expect(model.baseState == .outOfDate)
        try render(model, name: "dashboard-base-outofdate", scheme: scheme)
        await model.shutdown()
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func unreachable(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(service: .unreachable)
        try render(model, name: "dashboard-unreachable", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = try await PageFixture.emptyModel()
        try render(model, name: "dashboard-empty", scheme: scheme)
        try render(
            model, name: "dashboard-empty-narrow", scheme: scheme, width: PageFixture.narrowWidth,
            height: 1100)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        try render(model, name: "dashboard-full", scheme: scheme, height: 1200)
        try render(
            model, name: "dashboard-full-narrow", scheme: scheme, width: PageFixture.narrowWidth,
            height: 1700)
    }

    /// Ruling H4: the page fills a wide window (about 2000 points, less the sidebar), takes
    /// every column of the run table and the cards side by side; at the smallest window with no
    /// right panel it drops the duration and size columns.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func widths(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        try render(
            model, name: "dashboard-full-wide", scheme: scheme, width: Self.wideWidth,
            height: 1100)
        try render(
            model, name: "dashboard-full-window1024", scheme: scheme, width: Self.smallWindowWidth,
            height: 1300)
    }

    /// Ruling H4: a tall window lists more of the newest runs than a short one.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func manyRuns(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            runs: Self.manyRuns, images: [ModelFixture.readyBase, ModelFixture.projectImage])
        try render(
            model, name: "dashboard-many-tall", scheme: scheme, width: Self.wideWidth,
            height: 1500)
        try render(
            model, name: "dashboard-many-short", scheme: scheme, width: Self.wideWidth,
            height: 900)
    }

    /// A wide window of about 2000 points less the sidebar.
    static let wideWidth: CGFloat = 2000 - 220
    /// The smallest window (4.5) less the sidebar, with no right panel (ruling H1).
    static let smallWindowWidth: CGFloat = 1024 - 220

    /// Twenty ended runs of two projects, an hour apart, each with a size.
    static var manyRuns: [RunSummary] {
        (0..<20).map { index in
            var run = ModelFixture.sampleRuns[1]
            run.id = "r-many-\(index)"
            run.projectId = index.isMultiple(of: 2) ? "dutch-learning" : "notes-api"
            run.startedAt = ModelFixture.ago(Double(3600 * (index + 1)))
            run.endedAt = ModelFixture.ago(Double(3600 * (index + 1) - 600 - 60 * index))
            run.diskBytes = Int64(100_000_000 * (index + 1))
            return run
        }
    }

    @Test func columnCounts() {
        // Six tiles in a narrow page go three to a row, not four and two.
        #expect(AdaptiveGrid.columns(count: 6, width: 544, minWidth: 150, spacing: 12) == 3)
        #expect(AdaptiveGrid.columns(count: 6, width: 1740, minWidth: 150, spacing: 12) == 6)
        #expect(AdaptiveGrid.columns(count: 4, width: 544, minWidth: 300, spacing: 12) == 1)
        #expect(AdaptiveGrid.columns(count: 4, width: 764, minWidth: 300, spacing: 12) == 2)
        #expect(AdaptiveGrid.columns(count: 4, width: 1740, minWidth: 300, spacing: 12) == 4)
        #expect(AdaptiveGrid.columns(count: 0, width: 500, minWidth: 300, spacing: 12) == 1)
    }

    @Test func standbyWord() {
        var run = ModelFixture.sampleRuns[0]
        run.state = .paused
        run.standby = true
        #expect(DashboardRunTable.stateText(run) == "On standby")
        run.standby = false
        #expect(DashboardRunTable.stateText(run) == "Paused")
    }

    /// The full model holds what the Dashboard counts: one run running, one on standby, one
    /// starting, three changes waiting in one run, and disk use measured.
    @Test func fullModelNumbers() async throws {
        let model = try await PageFixture.fullModel()
        #expect(model.runs.filter { $0.state == .running }.count == 1)
        #expect(model.runs.filter { $0.state == .paused }.count == 1)
        #expect(model.activeRunCount == 3)
        let withChanges = try #require(model.runs.first { $0.id == PageFixture.runWithChanges })
        #expect(model.changes.chip(for: withChanges).toReview == 3)
        #expect(model.runs.compactMap(\.diskBytes).reduce(0, +) == 2_640_000_000)
        #expect(DashboardPage(model: model).runsNowSentence == "3 runs are active.")
    }

    @Test func emptyWords() async throws {
        let model = try await PageFixture.emptyModel()
        #expect(DashboardPage(model: model).runsNowSentence == "No run is active.")
        #expect(DashboardPage.noRunsSentence == "No run has started yet.")
        #expect(DashboardPage.noChangesSentence == "No changes are waiting for review.")
        #expect(DashboardPage.inRuns(1) == "In 1 run")
        #expect(DashboardPage.inRuns(2) == "In 2 runs")
    }

    /// The words of the open network notice: every run goes through its gateway and keys stay
    /// on the host, so the notice says so and names only what an open profile changes.
    @Test func noticeWords() {
        #expect(OpenNetworkNotice.title == "Open network")
        #expect(
            OpenNetworkNotice.body
                == "A run has an open network. Its traffic is not limited to the allow list, but Aviary records it. Your keys stay on this Mac, and the VM gets only placeholders."
        )
        #expect(!OpenNetworkNotice.body.contains("\u{2014}"))
    }

    /// The notice follows the run's mode; the profile decides only for an older daemon. The
    /// full rule is tested in `OpenNetworkNoticeTests`.
    @Test func noticeFollowsTheActiveRunsMode() {
        func run(_ profile: String, _ mode: NetworkMode?) -> RunSummary {
            RunSummary(
                id: "r", projectId: "p", agentId: "claude-code", state: .running, cwd: "/w",
                profile: profile, networkMode: mode)
        }
        #expect(!OpenNetworkNotice.shows(activeRuns: []))
        #expect(OpenNetworkNotice.shows(activeRuns: [run("strict", .open)]))
        #expect(!OpenNetworkNotice.shows(activeRuns: [run("open-network", .allowlist)]))
        #expect(OpenNetworkNotice.shows(activeRuns: [run("open-network", nil)]))
    }
}
