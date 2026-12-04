import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon for the Settings tab's pictures: fixed rows and one refusal.
private final class RenderSettingsClient: RunSettingsClient, @unchecked Sendable {
    let rows: [RunSettingRow]

    init(rows: [RunSettingRow]) { self.rows = rows }

    func runSettings(runId: String) async throws -> RunSettingsReply {
        RunSettingsReply(runId: runId, rows: rows)
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        throw AviaryError(.invalidState, message: "\(key) was not saved: the value is not valid.")
    }
}

@MainActor
private struct NoFolders: FolderPicking {
    func pickFolders() async -> [String] { [] }
}

/// Rulings L1, L6 and L7 of the wave 12 plan of M5: the Settings tab with a long further
/// folder and a refusal on a row, and the notice of a changed Mac copy, in both colour schemes,
/// to `.build/render/`. It checks only that each image is a non-empty PNG; looks are judged by
/// a person.
@MainActor @Suite struct RunSettingsRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static let longFolder =
        "/Users/someone/Projects/a-very-long-folder-name-for-the-shared-libraries/"
        + "and-one-more-level-that-is-long-too/libraries"

    private static let rows: [RunSettingRow] = [
        RunSettingRow(key: "run.agent.model", value: "opus", level: .agent, savable: true),
        RunSettingRow(key: "run.agent.effort", level: .default, savable: true),
        RunSettingRow(key: "run.agent.skipPermissions", value: "false", level: .default),
        RunSettingRow(
            key: "run.vm.profile", value: "standard", level: .default, savable: true,
            projectValue: "large"),
        RunSettingRow(key: "run.vm.cpus", value: "4", level: .global, savable: true),
        RunSettingRow(key: "run.vm.memory", value: "8GB", level: .project, savable: true),
        RunSettingRow(key: "run.network.mode", value: "allowlist", level: .run, savable: true),
        RunSettingRow(
            key: "run.network.allow", value: "github.com, pypi.org",
            values: ["github.com", "pypi.org"], level: .project),
        RunSettingRow(key: "run.filesystem.mode", value: "clone", level: .default),
        RunSettingRow(
            key: "run.filesystem.volumes", value: longFolder, values: [longFolder],
            level: .project, savable: true, projectValues: [longFolder, "/Users/someone/docs"]),
        RunSettingRow(key: "run.image.version", value: "3", level: .default),
    ]

    private func write(_ view: some View, name: String, scheme: ColorScheme, height: CGFloat)
        throws
    {
        let framed =
            view
            .frame(width: 900, height: height)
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
    func settingsTab(scheme: ColorScheme) async throws {
        let model = RunSettingsModel(
            runId: "run_1", projectPath: "/Users/someone/Projects/app",
            client: RenderSettingsClient(rows: Self.rows), cpuRange: 1...10, memoryRange: 1...64)
        await model.load()
        await model.save(.vmProfile, value: "small")
        #expect(
            model.rowErrors[.vmProfile] == "run.vm.profile was not saved: the value is not valid.")
        let view = RunSettingsTab(
            model: model,
            choices: RunSettingChoices(models: ["opus", "sonnet"], efforts: ["low", "high"]),
            picker: NoFolders()
        )
        .padding(16)
        try write(view, name: "runs-settings-tab", scheme: scheme, height: 900)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func macCopyNotice(scheme: ColorScheme) throws {
        let paths = (1...20).map {
            MacCopyChange.Path(
                folder: "/Users/someone/Projects/app",
                path: $0 == 1
                    ? "src/" + String(repeating: "deep/", count: 40) + "file.swift"
                    : "src/file\($0).swift")
        }
        let change = MacCopyChange(runId: "run_1", count: 57, paths: paths)
        let notice = try #require(MacCopyNotice(change: change))
        let view = MacCopyNoticeLine(notice: notice, expanded: true).padding(16)
        try write(view, name: "runs-mac-copy-notice", scheme: scheme, height: 520)
    }
}
