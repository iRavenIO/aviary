import AviaryAppCore
import SwiftUI
import Testing

/// Renders the Review page of ruling G4 in both colour schemes to `.build/render/`: an empty and
/// a full list, at the normal and the narrowest width. The list is given, so no daemon is asked.
@MainActor @Suite struct ReviewRenderTests {
    private func render(_ page: ReviewPage, name: String, scheme: ColorScheme) throws {
        try ShellRenderTests.render(page, name: name, scheme: scheme, width: 1040, height: 700)
        try ShellRenderTests.render(
            page, name: "\(name)-narrow", scheme: scheme, width: PageFixture.narrowWidth,
            height: 800)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = try await PageFixture.emptyModel()
        let list = ReviewListModel(client: nil, loaded: true)
        try render(
            ReviewPage(model: model, list: list, now: { ModelFixture.now }),
            name: "review-page-empty", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let runs = PageFixture.fullRuns
        var older = ModelFixture.sampleRuns[1]
        older.id = "r-6e2c90a4"
        older.projectId = "site"
        older.startedAt = ModelFixture.ago(200_000)
        older.endedAt = ModelFixture.ago(198_000)
        let items = [
            ReviewListItem(run: runs[3], changeSetId: "cs1", changeCount: 12, state: .pending),
            ReviewListItem(run: runs[4], changeSetId: "cs2", changeCount: 3, state: .partial),
            ReviewListItem(run: older, changeSetId: "cs3", changeCount: 1, state: .applied),
            ReviewListItem(run: runs[1], changeSetId: "cs4", changeCount: 5, state: .discarded),
        ]
        let list = ReviewListModel(client: nil, items: items, loaded: true)
        try render(
            ReviewPage(model: model, list: list, now: { ModelFixture.now }),
            name: "review-page-full", scheme: scheme)
    }

    @Test func words() {
        #expect(ReviewPage.emptyMessage == "No run has changes to review.")
    }
}
