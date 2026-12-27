import AppKit
import AviaryAppCore
import SwiftUI
import Testing

/// Renders the Images page in both colour schemes to `.build/render/`, with an empty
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
        try render(ImagesPage(model: model), name: "images-ready", scheme: scheme, height: 1200)
    }

    /// A build started by a run is joined and shown with its log while a run is active.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func building(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            service: .building(ModelFixture.buildLines), runs: ModelFixture.sampleRuns,
            images: [ModelFixture.readyBase])
        #expect(model.isBuilding && model.activeRunCount == 1)
        try render(
            ImagesPage(model: model), name: "images-building", scheme: scheme,
            height: 1400)
        await model.shutdown()
    }

    /// The app started the build by itself because the base is out of date.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func buildingByItself(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            service: .buildingByItself(ModelFixture.buildLines), runs: ModelFixture.sampleRuns,
            images: [ModelFixture.outOfDateBase])
        #expect(model.automaticBuildReason == .outOfDate)
        try render(
            ImagesPage(model: model), name: "images-building-auto", scheme: scheme,
            height: 1400)
        await model.shutdown()
    }

    /// The daemon refused the build; the page says why and that the base is out of date.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func refused(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            service: .refused(
                "The base image build needs 4 GB of memory and 2 GB are left in the budget. "
                    + "Stop a run or wait for one to end."),
            runs: ModelFixture.sampleRuns, images: [ModelFixture.outOfDateBase])
        #expect(model.baseBuildError != nil && !model.isBuilding)
        try render(
            ImagesPage(model: model), name: "images-refused", scheme: scheme,
            height: 1000)
        await model.shutdown()
    }

    /// The daemon lists the base as not built and refused the build for the disk rule.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func notBuilt(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            service: .refused("Less than 20 GB would be free after the build. Free some disk."),
            images: [ModelFixture.notBuiltBase])
        #expect(model.baseState == .missing)
        try render(
            ImagesPage(model: model), name: "images-notbuilt", scheme: scheme,
            height: 1000)
        await model.shutdown()
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func emptyModel(scheme: ColorScheme) async throws {
        let model = try await PageFixture.emptyModel()
        try render(ImagesPage(model: model), name: "images-empty", scheme: scheme)
        try render(
            ImagesPage(model: model), name: "images-empty-narrow", scheme: scheme,
            width: PageFixture.narrowWidth)
        try D3PagesRenderTests.drawStates(
            ImagesPage(model: model), "images-empty", scheme, height: 1000)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func fullModel(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        try render(ImagesPage(model: model), name: "images-full", scheme: scheme, height: 1200)
        try D3PagesRenderTests.everyWidth(ImagesPage(model: model), "images", scheme, height: 1300)
        try render(
            ImagesPage(model: model), name: "images-full-narrow", scheme: scheme,
            width: PageFixture.narrowWidth, height: 1400)
    }
}
