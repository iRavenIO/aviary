import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Renders the golden images of the Images page in both colour schemes to
/// `.build/render/`: none, one, many, and one with a very long tag and path at the page width
/// of the window's minimum size (1024 wide less the sidebar). It checks only that each image is
/// a non-empty PNG; looks are judged by a person. No daemon, process or real folder is involved.
@MainActor @Suite struct GoldenImagesRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    /// The page's width at the window's minimum size.
    static let minimumPageWidth = Tokens.Window.minimumWidth - Tokens.Sidebar.width

    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat = 900,
        height: CGFloat = 1400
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

    private static func id(_ n: Int) -> CustomImageID {
        CustomImageID(rawValue: String(format: "cimg_01J000000000000000000000%02d", n))!
    }

    private static func image(
        _ n: Int, agent: String = "claude-code", tag: String?, version: String,
        path: String = "/Users/preview-fixture/Sites/shop", inUse: Bool = false
    ) -> CustomImageSummary {
        CustomImageSummary(
            id: id(n), agentId: agent, projectId: "proj_\(n)", projectPath: path,
            tag: tag.flatMap(CustomImageTag.init), version: version,
            sizeBytes: 2_400_000_000 + Int64(n) * 100_000_000,
            createdAt: 1_765_000_000_000_000 + Int64(n) * 3_600_000_000, inUse: inUse)
    }

    private func model(_ images: [CustomImageSummary]) async throws -> AppModel {
        let model = try await ModelFixture.model(images: [ModelFixture.readyBase])
        model.golden.setPreview(images: images)
        return model
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func none(scheme: ColorScheme) async throws {
        let model = try await model([])
        #expect(model.golden.images(of: "claude-code").isEmpty)
        try render(ImagesPage(model: model), name: "golden-none", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func one(scheme: ColorScheme) async throws {
        let model = try await model([Self.image(1, tag: "python", version: "v0.1.0")])
        try render(ImagesPage(model: model), name: "golden-one", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func many(scheme: ColorScheme) async throws {
        let model = try await model([
            Self.image(1, tag: "python", version: "v0.1.0"),
            Self.image(2, tag: "python", version: "v0.1.1", inUse: true),
            Self.image(3, tag: nil, version: "v0.0.1"),
            Self.image(4, tag: "node-22", version: "v0.2.0", path: "/Users/preview-fixture/api"),
            Self.image(5, agent: "codex", tag: "rust", version: "v0.0.1"),
            Self.image(6, agent: "codex", tag: nil, version: "v0.1.0"),
        ])
        #expect(model.golden.agents(withBase: model.baseImageAgents) == ["claude-code", "codex"])
        try render(ImagesPage(model: model), name: "golden-many", scheme: scheme, height: 1800)
        try D3PagesRenderTests.drawStates(
            ImagesPage(model: model), "images-golden", scheme, height: 1700)
    }

    /// With many golden images the page is taller than the least window (680 pt).
    /// Hosted in AppKit at that size it scrolls inside itself, up and down only, so no row is
    /// cut at the bottom.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func manyScrollsAtTheLeastHeight(scheme: ColorScheme) async throws {
        let model = try await model(
            (1...6).map { Self.image($0, tag: "python", version: "v0.1.\($0)") })
        let size = CGSize(width: Self.minimumPageWidth, height: Tokens.Window.minimumHeight)
        let host = NSHostingView(
            rootView: ImagesPage(model: model).frame(width: size.width, height: size.height)
                .environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        // The page's `ViewThatFits` took its scroll view: one as large as the page, with a
        // vertical scroller. SwiftUI keeps its own document size, so the rows below the fold
        // are shown by the tall picture of `manyAtTheLeastWidth`.
        let page = scrollViews(in: host).first { $0.frame.size == size }
        #expect(page?.hasVerticalScroller == true, "the page does not scroll inside itself")
        #expect(page?.hasHorizontalScroller != true)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "golden-many-680-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// The same page at the least window's width, tall enough for every row.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func manyAtTheLeastWidth(scheme: ColorScheme) async throws {
        let model = try await model(
            (1...6).map { Self.image($0, tag: "python", version: "v0.1.\($0)") })
        try render(
            ImagesPage(model: model), name: "golden-many-1024", scheme: scheme,
            width: Self.minimumPageWidth, height: 1800)
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        let own = (view as? NSScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { scrollViews(in: $0) }
    }

    /// Pages can break on a long value: the tag and path are cut in
    /// the middle and the buttons keep their place at the window's minimum width.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func longTagAndPath(scheme: ColorScheme) async throws {
        let tag = "python-3.12-with-a-very-long-tag"
        #expect(tag.utf8.count == CustomImageTag.maxBytes)
        let path =
            "/Users/preview-fixture/Sites/clients/an-organisation-with-a-long-name/"
            + String(repeating: "deeply-nested-folder/", count: 12) + "the-project"
        let model = try await model([Self.image(1, tag: tag, version: "v0.12.345", path: path)])
        try render(
            ImagesPage(model: model), name: "golden-long", scheme: scheme,
            width: Self.minimumPageWidth)
        try render(
            GoldenImageRow(
                image: model.golden.images[0], golden: model.golden, enabled: true
            )
            .padding(Tokens.Spacing.xl),
            name: "golden-long-row", scheme: scheme, width: Self.minimumPageWidth, height: 160)
    }
}
