import AppKit
import SwiftUI
import Testing

/// Renders the sidebar and the empty Runs page in both colour schemes to `.build/render/`
/// (spec 16.1). It checks only that each image is a non-empty PNG; looks are judged by a
/// person (task 31). The view sources are compiled into this test bundle, so no app launch
/// is needed.
@MainActor @Suite struct ShellRenderTests {
    private static var renderDirectory: URL {
        // .../apps/Aviary/Tests/AviaryAppTests/ShellRenderTests.swift -> repository root
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(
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
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebar(scheme: ColorScheme) throws {
        try render(
            SidebarView(selection: .constant(.runs)), name: "sidebar", scheme: scheme,
            width: 240, height: 680)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func runsPage(scheme: ColorScheme) throws {
        try render(RunsPage(), name: "runs-empty", scheme: scheme, width: 1040, height: 800)
    }
}
