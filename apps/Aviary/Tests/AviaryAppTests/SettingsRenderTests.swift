import AppKit
import AviaryAppCore
import SwiftUI
import Testing

/// Renders the Settings page in both colour schemes to `.build/render/`, with (ruling G4) an
/// empty and a full model at the normal and the narrowest width. It checks only that each
/// image is a non-empty PNG; looks are judged by a person. The model comes from
/// `ModelFixture`, so no daemon, process or real folder is involved.
@MainActor @Suite struct SettingsRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat = 900, height: CGFloat = 700
    ) throws {
        let framed = view.frame(width: width, height: height).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func settings(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(configFileExists: true)
        let suite = "av-settings-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try render(
            SettingsPage(model: model, loginItem: FakeLoginItem(), defaults: defaults),
            name: "settings", scheme: scheme, height: 1300)
    }

    private func renderPage(_ model: AppModel, name: String, scheme: ColorScheme) throws {
        let suite = "av-settings-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let page = SettingsPage(model: model, loginItem: FakeLoginItem(), defaults: defaults)
        try render(page, name: name, scheme: scheme, height: 1300)
        try render(
            page, name: "\(name)-narrow", scheme: scheme, width: PageFixture.narrowWidth,
            height: 1300)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func emptyModel(scheme: ColorScheme) async throws {
        try renderPage(try await PageFixture.emptyModel(), name: "settings-empty", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func fullModel(scheme: ColorScheme) async throws {
        try renderPage(try await PageFixture.fullModel(), name: "settings-full", scheme: scheme)
    }

    @Test func fakeLoginItemIsUsed() async throws {
        let suite = "av-settings-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fake = FakeLoginItem(requiresApproval: true)
        let model = try await ModelFixture.model(configFileExists: true)
        try render(
            SettingsPage(model: model, loginItem: fake, defaults: defaults),
            name: "settings-approval", scheme: .dark, height: 1300)
        #expect(fake.calls.isEmpty)
        #expect(AppPresence.hideFromDock(in: defaults))
    }
}

/// A login item that never touches the system.
final class FakeLoginItem: LoginItemControl, @unchecked Sendable {
    var isEnabled = false
    var requiresApproval: Bool
    var calls: [Bool] = []
    init(requiresApproval: Bool = false) { self.requiresApproval = requiresApproval }
    func setEnabled(_ on: Bool) throws {
        calls.append(on)
        isEnabled = on
    }
}
