import AviaryAppCore
import SwiftUI
import Testing

/// Ruling H4: the pages that share the page layout fill a wide window. Renders Images and
/// Settings with the full model at about 2000 points less the sidebar, in both colour schemes,
/// to `.build/render/`. It checks only that each image is a non-empty PNG of that width; looks
/// are judged by a person.
@MainActor @Suite struct PageWidthRenderTests {
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func imagesWide(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        try ShellRenderTests.render(
            ImagesPage(model: model), name: "images-full-wide", scheme: scheme,
            width: DashboardRenderTests.wideWidth, height: 1000)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func settingsWide(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let suite = "av-settings-wide-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try ShellRenderTests.render(
            SettingsPage(model: model, loginItem: FakeLoginItem(), defaults: defaults),
            name: "settings-full-wide", scheme: scheme, width: DashboardRenderTests.wideWidth,
            height: 1300)
    }
}
