import AppKit
import AviaryDesignSystem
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

    /// Finding F4: the two panels share one toggle, mirrored, and one set of widths.
    @Test func panelsMirrorEachOther() {
        #expect(ShellSide.leading.symbol == "sidebar.left")
        #expect(ShellSide.trailing.symbol == "sidebar.right")
        #expect(ShellSide.leading.toggleLabel(shown: true) == "Hide the sidebar")
        #expect(ShellSide.trailing.toggleLabel(shown: false) == "Show the right panel")
        #expect(ShellPanelMetrics.minWidth == 220)
        #expect(ShellPanelMetrics.idealWidth == 240)
        #expect(ShellPanelMetrics.maxWidth == 300)
        #expect(AppNavigation().rightPanelShown)
    }

    @Test func rightPanelKeepsOnlyItsOwnersContent() {
        let slot = RightPanelSlot()
        let first = UUID()
        let second = UUID()
        slot.show(AnyView(Text("one")), owner: first)
        slot.show(AnyView(Text("two")), owner: second)
        // The first page goes after the second came: the second's content stays.
        slot.clear(owner: first)
        #expect(slot.content != nil)
        slot.clear(owner: second)
        #expect(slot.content == nil)
    }

    /// The two toggles side by side, as at the two ends of the toolbar.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panelToggles(scheme: ColorScheme) throws {
        let view = HStack {
            ShellPanelToggle(side: .leading, isShown: .constant(true))
            Spacer()
            ShellPanelToggle(side: .trailing, isShown: .constant(true))
        }
        .padding(8)
        .background(Color.av.bgWindow)
        try Self.render(
            view, name: "shell-panel-toggles", scheme: scheme, width: 480, height: 44)
    }

    @Test func sidebarGroups() {
        #expect(SidebarPage.real.map(\.title) == ["Dashboard", "Runs", "Images", "Settings"])
        #expect(SidebarPage.comingSoon.map(\.title) == ["Review", "Timeline", "Gateway"])
        #expect(SidebarPage.allCases.count == 7)
    }
}
