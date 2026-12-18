import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the request panel under the menu bar icon (shared folder plan, W7) to
/// `.build/render/request-panel.png`.
@MainActor @Suite struct AccessRequestPanelRenderTests {
    @Test func panelRenders() throws {
        let request = AccessRequest(
            id: "q-1", runId: "r-7c1e4a90", kind: .host, target: "registry.npmjs.org", port: 443,
            reason: "I need the npm registry to install the packages the tests use.",
            source: .agent, raisedAt: ModelFixture.ago(5))
        let run = RunSummary(
            id: "r-7c1e4a90", projectId: "aviary", agentId: "claude-code", state: .running,
            cwd: "/Users/me/Sites/aviary", profile: "default")
        let view = AccessRequestPanel(
            request: request, run: run, countText: "1 of 2", onAnswer: { _ in }
        )
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == Int(AccessRequestPanel.width * 2))
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: dir.appendingPathComponent("request-panel.png"))
    }

    /// Desktop SSH plan, 9.4: the Desktop folder request, with Deny, This session and Always.
    @Test func desktopFolderPanelRenders() throws {
        let request = AccessRequest(
            id: "q-2", runId: "r-7c1e4a90", kind: .path,
            target: "/Users/me/Sites/aviary/daemon/aviaryd",
            reason: "Claude Desktop wants to change files in /Users/me/Sites/aviary/daemon/aviaryd",
            source: .agent, raisedAt: ModelFixture.ago(5))
        #expect(AccessRequestPanel.answers(request) == [.deny, .session, .project])
        let view = AccessRequestPanel(
            request: request,
            run: RunSummary(
                id: "r-7c1e4a90", projectId: "aviary", agentId: "claude-code", state: .running,
                cwd: "/Users/me/Sites/aviary", profile: "default", title: "Claude Desktop"),
            countText: nil, onAnswer: { _ in }
        )
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: dir.appendingPathComponent("request-panel-desktop-folder.png"))
    }
}
