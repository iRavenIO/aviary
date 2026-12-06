import AppKit
import AviaryAppCore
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
        #expect(rep.pixelsWide == Int(MenuBarPopover.width * 2))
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

    @Test func cardsSpeakTheirValue() {
        let card = PanelCard(
            symbol: "internaldrive", tint: .cyan, title: "Disk", value: "40 GB free",
            detail: "Free on this Mac's disk")
        #expect(card.spokenLabel == "Disk: 40 GB free. Free on this Mac's disk")
        let bare = PanelCard(
            symbol: "checklist", tint: .amber, title: "Changes to review",
            value: "Nothing to review", detail: nil)
        #expect(bare.spokenLabel == "Changes to review: Nothing to review")
    }

    /// B3: the picker of the Images page and setup step 3, in both colour schemes.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func baseImagePicker(scheme: ColorScheme) throws {
        let choices = BaseImageChoice.choices(
            agents: [
                SetupAgent(id: "claude-code", title: "Claude Code", version: "2.1.332"),
                SetupAgent(id: "codex", title: "Codex", version: "0.174.0"),
            ], recommendedId: nil)
        let view = BaseImagePicker(choices: choices, selection: .constant("claude-code"))
            .frame(width: 420).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(rep.pixelsWide == 840)
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(
            to: dir.appendingPathComponent("base-picker-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test func clickKinds() {
        #expect(StatusClick.opensPopover(type: .leftMouseUp, modifiers: []))
        #expect(StatusClick.opensPopover(type: .leftMouseUp, modifiers: .shift))
        #expect(!StatusClick.opensPopover(type: .rightMouseUp, modifiers: []))
        #expect(!StatusClick.opensPopover(type: .leftMouseUp, modifiers: .control))
    }
}
