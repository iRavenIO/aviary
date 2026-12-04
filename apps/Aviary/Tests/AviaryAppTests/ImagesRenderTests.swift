import AppKit
import AviaryAppCore
import SwiftUI
import Testing

/// Renders the Images page in both colour schemes to `.build/render/`, with (ruling G4) an empty
/// and a full model at the normal and the narrowest width. It checks only that each
/// image is a non-empty PNG; looks are judged by a person. The model comes from
/// `ModelFixture`, so no daemon, process or real folder is involved.
@MainActor @Suite struct ImagesRenderTests {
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
    func noBase(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(images: [ModelFixture.missingBase])
        try render(ImagesPage(model: model), name: "images-nobase", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func ready(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            images: [ModelFixture.readyBase, ModelFixture.projectImage])
        try render(ImagesPage(model: model), name: "images-ready", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func building(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            service: .building([
                "Downloading the Linux image", "Verifying the checksum",
                "Installing packages (12 of 40)",
            ]), images: [ModelFixture.readyBase])
        try render(ImagesPage(model: model), name: "images-building", scheme: scheme)
        await model.cancelBuild()
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func emptyModel(scheme: ColorScheme) async throws {
        let model = try await PageFixture.emptyModel()
        try render(ImagesPage(model: model), name: "images-empty", scheme: scheme)
        try render(
            ImagesPage(model: model), name: "images-empty-narrow", scheme: scheme,
            width: PageFixture.narrowWidth)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func fullModel(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        try render(ImagesPage(model: model), name: "images-full", scheme: scheme, height: 1000)
        try render(
            ImagesPage(model: model), name: "images-full-narrow", scheme: scheme,
            width: PageFixture.narrowWidth, height: 1100)
    }
}
