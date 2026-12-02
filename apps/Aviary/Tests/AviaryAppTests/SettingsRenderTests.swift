import AppKit
import SwiftUI
import Testing

/// Renders the Settings page in both colour schemes to `.build/render/`. It checks only that each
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
        try render(SettingsPage(model: model), name: "settings", scheme: scheme)
    }
}
