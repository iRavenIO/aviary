import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// D8: renders the Claude Desktop tab of Settings in both colour schemes to `.build/render/`.
/// It checks only that each image is a non-empty PNG; looks are judged by a person. A fake
/// client and a temporary home stand in for the daemon and the files.
@MainActor @Suite struct ClaudeDesktopRenderTests {
    private struct FakeDesktop: DesktopClient {
        func sshKeyPath() async throws -> String { "/data/ssh/id_ed25519" }
        func desktopRoots() async throws -> DesktopRootsReply {
            DesktopRootsReply(
                roots: [
                    "/Users/preview/Desktop", "/Users/preview/Documents", "/Users/preview/Sites",
                ],
                custom: false,
                skipped: [
                    DesktopSkippedFolder(
                        path: "/Users/preview/Work", reason: "held by another running run")
                ])
        }
        func setDesktopRoots(_ roots: [String]) async throws -> DesktopRootsReply {
            DesktopRootsReply(roots: roots, custom: true)
        }
    }

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat = 900, height: CGFloat = 900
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

    private func page(on: Bool) async throws -> (SettingsPage, String, UserDefaults) {
        let home = NSTemporaryDirectory() + "av-d8-render-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let desktop = ClaudeDesktopModel(
            setup: DesktopSSHSetup(home: home), client: FakeDesktop(),
            executable: "/bin/sh")
        if on { await desktop.confirmEnable() }
        await desktop.refresh()
        let model = try await ModelFixture.model(configFileExists: true)
        let suite = "av-desktop-render-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let page = SettingsPage(
            model: model, loginItem: FakeLoginItem(), defaults: defaults, tab: .desktop,
            desktop: desktop)
        return (page, home, defaults)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func desktopOn(scheme: ColorScheme) async throws {
        let (page, home, _) = try await page(on: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        try render(page, name: "settings-desktop-on", scheme: scheme)
        try render(
            page, name: "settings-desktop-on-narrow", scheme: scheme,
            width: PageFixture.narrowWidth)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func desktopOff(scheme: ColorScheme) async throws {
        let (page, home, _) = try await page(on: false)
        defer { try? FileManager.default.removeItem(atPath: home) }
        try render(page, name: "settings-desktop-off", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func confirmSheet(scheme: ColorScheme) async throws {
        let home = NSTemporaryDirectory() + "av-d8-sheet-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let desktop = ClaudeDesktopModel(
            setup: DesktopSSHSetup(home: home), client: FakeDesktop(), executable: "/bin/sh")
        let section = ClaudeDesktopSection(model: desktop, runs: [], stop: { _ in })
        try render(
            section.confirmSheet.background(Color.av.bgWindow), name: "settings-desktop-confirm",
            scheme: scheme, width: 520, height: 520)
    }
}
