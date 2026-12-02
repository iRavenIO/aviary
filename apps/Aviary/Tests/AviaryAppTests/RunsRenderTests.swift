import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the Runs page in three states, in both colour schemes, to `.build/render/`. It
/// checks only that each image is a non-empty PNG; looks are judged by a person.
@MainActor @Suite struct RunsRenderTests {
    private static var renderDirectory: URL {
        // .../apps/Aviary/Tests/AviaryAppTests/RunsRenderTests.swift -> repository root
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(_ view: V, name: String, scheme: ColorScheme) throws {
        let width: CGFloat = 1000
        let height: CGFloat = 640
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
    func empty(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model()
        try render(
            RunsPage(model: model, now: { ModelFixture.now }), name: "runs-empty", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func list(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        #expect(model.visibleRuns.count == 3)
        try render(
            RunsPage(model: model, now: { ModelFixture.now }), name: "runs-list", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func selected(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        model.selectedRunID = "r-7c1e4a90"
        #expect(model.selectedRun != nil)
        try render(
            RunsPage(model: model, now: { ModelFixture.now }), name: "runs-selected",
            scheme: scheme)
    }
}
