import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the Dashboard in both colour schemes to `.build/render/`: no base image, ready with
/// two active runs, the service unreachable, and (ruling G4) an empty and a full model, each also
/// at the narrowest width the page column gets.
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
        try render(model, name: "dashboard-ready", scheme: scheme, height: 1000)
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
        try render(model, name: "dashboard-full", scheme: scheme, height: 1000)
        try render(
            model, name: "dashboard-full-narrow", scheme: scheme, width: PageFixture.narrowWidth,
            height: 1700)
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

    @Test func noticeWords() {
        #expect(DashboardPage.noticeTitle == "Preview build")
        #expect(
            DashboardPage.noticeBody
                == "This build does not keep Aviary's main security promise. The network of a run is not controlled, and your keys are not kept out of the VM. Use it only with projects and keys you would give the agent directly."
        )
    }
}
