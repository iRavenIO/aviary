import AppKit
import SwiftUI
import Testing

/// Renders the sidebar in both colour schemes to `.build/render/` (spec 16.1). It checks only
/// that each image is a non-empty PNG; looks are judged by a person. The view sources are
/// compiled into this test bundle, so no app launch is needed. The `render` helper is shared by
/// the other render tests of the app.
@MainActor @Suite struct ShellRenderTests {
    static var renderDirectory: URL {
        // .../apps/Aviary/Tests/AviaryAppTests/ShellRenderTests.swift -> repository root
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    static func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat, height: CGFloat
    ) throws {
        let framed =
            view
            .frame(width: width, height: height)
            .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == Int(width) * 2)
        try FileManager.default.createDirectory(
            at: renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebar(scheme: ColorScheme) throws {
        try Self.render(
            SidebarView(selection: .constant(.runs), activeRunCount: 2), name: "sidebar",
            scheme: scheme, width: 240, height: 680)
    }

    @Test func navigationOpensTheNewestRun() async throws {
        let model = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns, images: [ModelFixture.readyBase])
        let navigation = AppNavigation()
        #expect(navigation.page == .runs)
        #expect(navigation.selectedRunId == nil)
        navigation.page = .settings
        navigation.openNewestRun(in: model)
        #expect(navigation.page == .runs)
        #expect(navigation.selectedRunId == model.newestRunId)
        #expect(navigation.selectedRunId != nil)
        #expect(navigation.sidebarVisibility == .detailOnly)
        #expect(model.selectedRunID == model.newestRunId)
    }

    @Test func sidebarGroups() {
        #expect(SidebarPage.real.map(\.title) == ["Dashboard", "Runs", "Images", "Settings"])
        #expect(SidebarPage.comingSoon.map(\.title) == ["Review", "Timeline", "Gateway"])
        #expect(SidebarPage.allCases.count == 7)
    }
}
