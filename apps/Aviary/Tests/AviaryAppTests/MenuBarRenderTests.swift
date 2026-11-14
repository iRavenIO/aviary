import AppKit
import SwiftUI
import Testing

/// Renders the static menu bar popover (spec 5.17) in both colour schemes to `.build/render/`.
/// It checks only that each image is a non-empty PNG of the expected width.
@MainActor @Suite struct MenuBarRenderTests {
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func popover(scheme: ColorScheme) throws {
        let view = MenuBarPopover().environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == 800)
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        let dir = url.appendingPathComponent(".build/render", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(
            to: dir.appendingPathComponent("menubar-\(scheme == .dark ? "dark" : "light").png"))
    }
}
