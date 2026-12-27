import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Renders of the sign-in step "Use Aviary from Claude Desktop" in both colour
/// schemes to `.build/render/`: first view, switched off, and done. A temporary home folder only.
@MainActor @Suite struct DesktopStepRenderTests {
    private struct FakeDesktop: DesktopClient {
        func sshKeyPath() async throws -> String { "/data/ssh/id_ed25519" }
        func desktopRoots() async throws -> DesktopRootsReply {
            DesktopRootsReply(roots: [], custom: false)
        }
        func setDesktopRoots(_ roots: [String]) async throws -> DesktopRootsReply {
            DesktopRootsReply(roots: roots, custom: true)
        }
        func removeDesktopWritable(_ path: String) async throws -> DesktopRootsReply {
            DesktopRootsReply(roots: [], custom: false)
        }
    }

    private func make() throws -> (DesktopStepModel, String) {
        let home = NSTemporaryDirectory() + "av-q9-render-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let model = DesktopStepModel(
            setup: DesktopSSHSetup(home: home), client: FakeDesktop(), executable: "/bin/sh")
        return (model, home)
    }

    private func draw(_ model: DesktopStepModel, name: String, scheme: ColorScheme) throws {
        try ShellRenderTests.render(
            DesktopStepCard(model: model).padding(Tokens.Spacing.l)
                .background(Color.av.bgWindow),
            name: name, scheme: scheme, width: 520, height: 240)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func firstView(scheme: ColorScheme) throws {
        let (model, home) = try make()
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(model.wantsOn)
        try draw(model, name: "setup-desktop-step", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func switchedOff(scheme: ColorScheme) throws {
        let (model, home) = try make()
        defer { try? FileManager.default.removeItem(atPath: home) }
        model.wantsOn = false
        try draw(model, name: "setup-desktop-step-off", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func done(scheme: ColorScheme) async throws {
        let (model, home) = try make()
        defer { try? FileManager.default.removeItem(atPath: home) }
        model.markShown()
        await model.goOn()
        #expect(model.afterLine == DesktopStepModel.afterText)
        try draw(model, name: "setup-desktop-step-done", scheme: scheme)
    }
}
