import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders both tabs of the Images page in both colour schemes to `.build/render/`. It checks
/// only that each image is a non-empty PNG; looks are judged by a person. The container cache
/// list is a preview with no daemon behind it.
@MainActor @Suite struct ContainerImagesRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat = 900, height: CGFloat = 1000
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

    private static let digest = "sha256:" + String(repeating: "4f", count: 32)

    private static var cache: ContainerImagesModel {
        let model = ContainerImagesModel(client: nil)
        model.setPreview(
            ContainerImagesReply(
                images: [
                    ContainerImage(
                        repository: "library/postgres", tag: "16", digest: digest,
                        sizeBytes: 438_000_000, lastUsed: 1_765_700_000_000_000),
                    ContainerImage(
                        repository: "library/redis", tag: "7-alpine", digest: digest,
                        sizeBytes: 41_000_000, lastUsed: 1_765_600_000_000_000),
                    ContainerImage(
                        repository: "library/node", tag: "22-bookworm-slim", digest: digest,
                        sizeBytes: 220_000_000, lastUsed: 1_765_500_000_000_000),
                ], totalBytes: 650_000_000))
        return model
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func vmTab(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns,
            images: [ModelFixture.readyBase, ModelFixture.projectImage])
        try render(
            ImagesPage(model: model, tab: .vm, containers: Self.cache), name: "images-tab-vm",
            scheme: scheme, height: 1200)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func containerTab(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(images: [ModelFixture.readyBase])
        try render(
            ImagesPage(model: model, tab: .container, containers: Self.cache),
            name: "images-tab-container", scheme: scheme, height: 1500)
        try D3PagesRenderTests.drawStates(
            ImagesPage(model: model, tab: .container, containers: Self.cache),
            "images-container", scheme, height: 1500)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func emptyContainerTab(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(images: [ModelFixture.readyBase])
        try render(
            ImagesPage(
                model: model, tab: .container, containers: ContainerImagesModel(client: nil)),
            name: "images-tab-container-empty", scheme: scheme, height: 700)
    }
}
