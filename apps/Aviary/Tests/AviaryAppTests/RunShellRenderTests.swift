import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Ruling J3: the Terminal tab with the shell terminals' part closed, open with two tabs, with a
/// tab being renamed and with a shell that ended, in both colour schemes, to `.build/render/`.
/// It checks only that each image is a non-empty PNG; looks are judged by a person.
@MainActor @Suite struct RunShellRenderTests {
    /// Opens nothing: the render shells have no link.
    struct NoShells: ShellClient {
        func openShell(runId: String, rows: Int, columns: Int) async throws -> TerminalLink {
            throw AviaryError(.invalidState, message: "No shells in a render.")
        }
    }

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static let prompt =
        "guest@aviary:/work$ ls\nREADME.md  Package.swift  src\nguest@aviary:/work$ "

    private func render(
        _ shells: RunShells, name: String, scheme: ColorScheme, tab: TraceTab = .terminal
    ) throws {
        let run = ModelFixture.sampleRuns[0]
        let view = RunTracePage(
            run: run, now: ModelFixture.now, showsPanel: false, timeline: nil, network: nil,
            feed: nil, tab: .constant(tab),
            terminalPreview: "$ claude\n\nWhat should we work on?\n\n> ",
            shells: shells)
        let framed =
            view
            .frame(width: 900, height: 560)
            .background(Color(nsColor: scheme == .dark ? .black : .white))
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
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

    private var runId: String { ModelFixture.sampleRuns[0].id }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func partClosed(scheme: ColorScheme) throws {
        let shells = RunShells(client: NoShells())
        try render(shells, name: "runs-shells-closed", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func twoTabs(scheme: ColorScheme) throws {
        let shells = RunShells(client: NoShells())
        shells.setPreview(
            runId: runId,
            shells: [
                (name: "bash 1", state: .open, text: Self.prompt),
                (name: "bash 2", state: .open, text: "guest@aviary:/work$ "),
            ])
        try render(shells, name: "runs-shells-two-tabs", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func renaming(scheme: ColorScheme) throws {
        let shells = RunShells(client: NoShells())
        shells.setPreview(
            runId: runId,
            shells: [
                (name: "bash 1", state: .open, text: Self.prompt),
                (name: "bash 2", state: .open, text: "guest@aviary:/work$ "),
            ],
            renaming: 1, draft: "server")
        try render(shells, name: "runs-shells-renaming", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func shellEnded(scheme: ColorScheme) throws {
        let shells = RunShells(client: NoShells())
        shells.setPreview(
            runId: runId,
            shells: [
                (name: "bash 1", state: .open, text: Self.prompt),
                (name: "logs", state: .ended, text: "guest@aviary:/work$ exit\nlogout\n"),
            ],
            selected: 1)
        try render(shells, name: "runs-shells-ended", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panelOnTimelineTab(scheme: ColorScheme) throws {
        let shells = RunShells(client: NoShells())
        shells.setPreview(
            runId: runId, shells: [(name: "bash 1", state: .open, text: Self.prompt)])
        try render(shells, name: "runs-shells-timeline-open", scheme: scheme, tab: .timeline)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panelClosedOnTimelineTab(scheme: ColorScheme) throws {
        let shells = RunShells(client: NoShells())
        try render(shells, name: "runs-shells-timeline-closed", scheme: scheme, tab: .timeline)
    }
}
