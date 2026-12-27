import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// What the pages show before the service has answered, the way from a page into a part of
/// Settings, and the room of a scroll bar.
@MainActor @Suite struct FirstAnswerRenderTests {
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func imagesWhileTheyLoad(scheme: ColorScheme) async throws {
        let model = try PageFixture.makeModel(
            runs: [], images: [ModelFixture.readyBase], changes: nil)
        #expect(VMImagesTab.isLoading(model, serviceReachable: true))
        #expect(!VMImagesTab.isLoading(model, serviceReachable: false))
        try RunPicture.write(
            ImagesPage(model: model), name: "images-loading", scheme: scheme,
            size: CGSize(width: 900, height: 500))
        await model.refresh()
        #expect(!VMImagesTab.isLoading(model, serviceReachable: true))
        #expect(!VMImagesTab.showsEmptyState(model))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func settingsWithoutAFile(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model()
        #expect(await model.makeConfigFile() == false)
        try RunPicture.write(
            SettingsPage(model: model, loginItem: FakeLoginItem(), defaults: MemoryDefaults()),
            name: "settings-create-file", scheme: scheme, size: CGSize(width: 900, height: 900))
    }

    @Test func settingsOpensOnTheAskedPart() {
        let navigation = AppNavigation(page: .network)
        navigation.openSettings(.network)
        #expect(navigation.page == .settings && navigation.settingsTab == .network)
        navigation.page = .runs
        navigation.page = .settings
        #expect(navigation.settingsTab == .general)
    }

    /// The scroll bar of New Run lies over the last points of what scrolls: no field reaches there.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func theScrollBarOfNewRunStandsBesideTheFields(scheme: ColorScheme) throws {
        let sheet = NewRunSheet(
            agents: [NewRunAgent(id: "codex", title: "Codex", effortLevels: ["low", "high"])],
            moreShown: true, onStart: { _ in }, onCancel: {})
        let size = CGSize(width: NewRunSheet.width, height: 620)
        try RunPicture.write(
            sheet.environment(\.avStaticLayout, false), name: "new-run-scroll", scheme: scheme,
            size: size)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: sheet.frame(width: size.width, height: size.height))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let scroll = try #require(
            Self.all(NSScrollView.self, in: host).max { $0.frame.height < $1.frame.height })
        #expect((scroll.documentView?.frame.height ?? 0) > scroll.contentView.bounds.height)
        let fields = Self.all(NSTextField.self, in: scroll)
        #expect(!fields.isEmpty)
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
        for field in fields {
            #expect(field.convert(field.bounds, to: scroll).maxX <= scroll.bounds.maxX - bar)
        }
    }

    private static func all<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        view.subviews.flatMap { ($0 as? V).map { [$0] } ?? [] + all(type, in: $0) }
    }
}
