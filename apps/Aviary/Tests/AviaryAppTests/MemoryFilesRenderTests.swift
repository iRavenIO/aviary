import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Renders the Memory tab with saved memory files in three states (written in this run, saved by
/// an earlier run, no memory) to `.build/render/`. It checks only that each image is a non-empty
/// PNG; looks are judged by a person.
@MainActor @Suite struct MemoryFilesRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static let files = [
        RunMemoryFile(
            path: ".claude/CLAUDE.md",
            text: "# Notes\n\n- Use pnpm, not npm.\n- Tests live in `Tests/`.\n",
            sizeBytes: 62, truncated: false),
        RunMemoryFile(
            path: ".claude/memory/style.md",
            text: "Prefer small functions.\nNo em dashes in docs.\n", sizeBytes: 47,
            truncated: false),
    ]

    private func render(_ reply: RunMemoryReply, name: String, scheme: ColorScheme) throws {
        let model = MemoryTabModel(
            runId: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4", loader: nil,
            files: RunMemoryModel(runId: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4", reply: reply))
        let view = MemoryTabView(model: model, events: [], range: nil, onShowAll: {})
            .padding(16)
            .frame(width: 900, height: 420, alignment: .topLeading)
            .background(Color(nsColor: scheme == .dark ? .black : .white))
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: view)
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
    func thisRun(scheme: ColorScheme) throws {
        try render(
            RunMemoryReply(
                files: Self.files,
                source: RunMemorySource(kind: .thisRun, runNumber: 5, runCount: 5)),
            name: "memory-files-this-run", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func earlierRun(scheme: ColorScheme) throws {
        try render(
            RunMemoryReply(
                files: Self.files,
                source: RunMemorySource(kind: .earlierRun, runNumber: 4, runCount: 5)),
            name: "memory-files-earlier-run", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) throws {
        try render(.empty, name: "memory-files-empty", scheme: scheme)
    }
}
