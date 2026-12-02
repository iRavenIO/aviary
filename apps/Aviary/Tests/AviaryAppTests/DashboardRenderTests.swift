import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the Dashboard in three states, in both colour schemes, to `.build/render/`:
/// no base image, ready with two active runs, and the service unreachable.
@MainActor @Suite struct DashboardRenderTests {
    private func render(_ model: AppModel, name: String, scheme: ColorScheme) throws {
        try ShellRenderTests.render(
            DashboardPage(model: model), name: name, scheme: scheme, width: 1040, height: 800)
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
        try render(model, name: "dashboard-ready", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func unreachable(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(service: .unreachable)
        try render(model, name: "dashboard-unreachable", scheme: scheme)
    }

    @Test func noticeWords() {
        #expect(DashboardPage.noticeTitle == "Preview build")
        #expect(
            DashboardPage.noticeBody
                == "This build does not keep Aviary's main security promise. The network of a run is not controlled, and your keys are not kept out of the VM. Use it only with projects and keys you would give the agent directly."
        )
    }
}
