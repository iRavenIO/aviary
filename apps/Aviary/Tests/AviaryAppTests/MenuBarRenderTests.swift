import AppKit
import SwiftUI
import Testing

/// Renders the menu bar popover (spec 5.17, ruling S14) in both colour schemes to
/// `.build/render/`. It checks only that each image is a non-empty PNG of the expected width.
@MainActor @Suite struct MenuBarRenderTests {
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func popover(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(
            runs: ModelFixture.sampleRuns, images: [ModelFixture.readyBase])
        let view = MenuBarPopover(model: model).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == 800)
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(
            to: dir.appendingPathComponent("menubar-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test func emptyAndUnreachable() async throws {
        let model = try await ModelFixture.model(service: .unreachable)
        let renderer = ImageRenderer(content: MenuBarPopover(model: model))
        #expect(renderer.nsImage != nil)
    }

    @Test func clickKinds() {
        #expect(StatusClick.opensPopover(type: .rightMouseUp, modifiers: []))
        #expect(StatusClick.opensPopover(type: .leftMouseUp, modifiers: .control))
        #expect(!StatusClick.opensPopover(type: .leftMouseUp, modifiers: []))
        #expect(!StatusClick.opensPopover(type: .leftMouseUp, modifiers: .shift))
    }
}
