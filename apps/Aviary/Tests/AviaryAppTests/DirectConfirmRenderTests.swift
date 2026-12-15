import AppKit
import AviaryAppCore
import SwiftUI
import Testing

/// Renders the Direct mount confirmation (shared folder plan, W6) to
/// `.build/render/direct-confirm.png`.
@MainActor @Suite struct DirectConfirmRenderTests {
    @Test func confirmationRenders() throws {
        let view = DirectShareConfirmView(
            folder: "/Users/me/Sites/my-project", onConfirm: {}, onCancel: {}
        )
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == Int(DirectShareConfirmView.width * 2))
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: dir.appendingPathComponent("direct-confirm.png"))
    }
}
