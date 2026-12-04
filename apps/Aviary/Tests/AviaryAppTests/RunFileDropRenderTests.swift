import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Ruling I3: the open run's page while files are dragged over it (the drop highlight and the
/// "Copying" line) and after a refusal (the error line), in both colour schemes, to
/// `.build/render/`. It checks only that each image is a non-empty PNG; looks are judged by a
/// person.
@MainActor @Suite struct RunFileDropRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render(_ drop: RunFileDrop, name: String, scheme: ColorScheme) throws {
        let run = ModelFixture.sampleRuns[0]
        let view = RunTracePage(
            run: run, now: ModelFixture.now, showsPanel: false, timeline: nil, network: nil,
            feed: nil, tab: .constant(.terminal),
            terminalPreview: "$ claude\n\nWhat should we work on?\n\n> ",
            fileDrop: drop)
        let framed =
            view
            .frame(width: 900, height: 420)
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

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func dropHighlight(scheme: ColorScheme) throws {
        let drop = RunFileDrop(runId: "run_1", projectPath: "/p", phase: .copying(2))
        drop.isTargeted = true
        try render(drop, name: "runs-file-drop-highlight", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func errorLine(scheme: ColorScheme) throws {
        let drop = RunFileDrop(
            runId: "run_1", projectPath: "/p", phase: .failed("A folder cannot be taken: src."))
        try render(drop, name: "runs-file-drop-error", scheme: scheme)
    }
}
