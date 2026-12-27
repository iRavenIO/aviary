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

/// The Settings tab with a long further
/// folder and a refusal on a row, and the notice of a changed Mac copy, in both colour schemes,
/// to `.build/render/`. It checks only that each image is a non-empty PNG; looks are judged by
/// a person.
@MainActor @Suite struct RunSettingsRenderTests {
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

    private func write(
        _ view: some View, name: String, scheme: ColorScheme, height: CGFloat, width: CGFloat = 900
    ) throws {
        try RunPicture.write(
            view, name: name, scheme: scheme, size: CGSize(width: width, height: height))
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
            picker: NoFolders()
        )
        .padding(16)
        try write(view, name: "runs-settings-tab", scheme: scheme, height: 1300)
        // The narrowest place of the tab, as it is and with longer words.
        for longer in [false, true] {
            try write(
                view.environment(
                    \.dialogWords, AccessRequestDesignRenderTests.words(longer: longer)),
                name: longer ? "t11-run-settings-longer" : "t11-run-settings-narrow",
                scheme: scheme, height: 1500, width: longer ? 640 : Tokens.Panel.leastTabWidth)
        }
    }

    /// Beside a refusal the row still says what the run has.
    @Test func aRefusalStillSaysWhatTheRunHas() async throws {
        let model = RunSettingsModel(
            runId: "run_1", projectPath: "/Users/someone/Projects/app",
            client: RenderSettingsClient(rows: Self.rows), cpuRange: 1...10, memoryRange: 1...64)
        await model.load()
        func item(_ key: RunSettingKey) throws -> RunSettingItem {
            try #require(
                model.sections(choices: RunSettingChoices()).flatMap(\.items)
                    .first { $0.key == key })
        }
        #expect(RunSettingsTab.runValue(try item(.vmProfile)) == "This run has: standard")
        #expect(RunSettingsTab.runValue(try item(.networkMode)) == nil)
        await model.save(.networkMode, value: "open")
        let refused = try item(.networkMode)
        #expect(refused.error != nil)
        #expect(RunSettingsTab.runValue(refused) == "This run has: Allow list")
    }

    private static let runId = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"

    /// Rows of the Ports and Firewall groups.
    private static let firewallRows: [RunSettingRow] = [
        RunSettingRow(
            key: "run.network.deny", values: ["*.tracker.example", "ads.example"],
            level: .project, savable: true, projectValues: ["*.tracker.example", "ads.example"]),
        RunSettingRow(
            key: "run.network.blockAddresses", values: ["198.51.100.0/24", "2001:db8::/32"],
            level: .global, savable: true, projectValues: ["198.51.100.0/24"]),
        RunSettingRow(
            key: "run.network.blockCountries", values: ["KP"], level: .default, savable: true),
        RunSettingRow(
            key: "run.network.tlsPassthrough", values: ["bank.example"], level: .run,
            savable: true, projectValues: []),
        RunSettingRow(
            key: "run.ports", values: ["3000", "8080:80", "9000"], level: .project,
            savable: true, projectValues: ["3000", "8080:80", "9000", "5432"]),
    ]

    private static func portEvent(
        id: Int, mac: Int, guest: Int, _ state: PortForwardState.State, _ why: String = ""
    ) -> Event {
        var event = PortForwardState(
            runId: runId, macPort: mac, guestPort: guest, state: state, reason: why
        ).event(at: Int64(id))!
        event.id = id
        return event
    }

    /// The Firewall and Ports groups with live port states, the country names and a refusal
    /// on the addresses row.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func firewallAndPorts(scheme: ColorScheme) async throws {
        let model = RunSettingsModel(
            runId: Self.runId, projectPath: "/Users/someone/Projects/app",
            client: RenderSettingsClient(rows: Self.firewallRows), cpuRange: 1...10,
            memoryRange: 1...64)
        await model.load()
        await model.addEntry(.networkBlockAddresses, "10.0.0.0/8")
        #expect(model.rowErrors[.networkBlockAddresses] != nil)
        let events = [
            Self.portEvent(id: 1, mac: 3000, guest: 3000, .listening),
            Self.portEvent(id: 2, mac: 8080, guest: 80, .inUse, "another process holds the port"),
            Self.portEvent(id: 3, mac: 9000, guest: 9000, .closed),
        ]
        let view = RunSettingsTab(
            model: model,
            choices: RunSettingChoices(
                countries: [
                    RunSettingCountry(code: "KP", name: "North Korea"),
                    RunSettingCountry(code: "RU", name: "Russia"),
                ]),
            picker: NoFolders(), events: events
        )
        .padding(16)
        try write(view, name: "runs-settings-firewall-ports", scheme: scheme, height: 1100)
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

    /// The synced count and one file changed on both sides.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func macCopyNoticeWithSyncAndConflict(scheme: ColorScheme) throws {
        let change = MacCopyChange(
            runId: "run_1", count: 1,
            paths: [.init(folder: "/Users/someone/Projects/app", path: "src/App.swift")],
            synced: 4, conflicts: ["/Users/someone/Projects/app/src/App.swift"])
        let notice = try #require(MacCopyNotice(change: change))
        let view = MacCopyNoticeLine(notice: notice, onTake: { _ in nil })
            .frame(width: 560, alignment: .leading)
            .padding(16)
        try write(view, name: "runs-mac-copy-sync-conflict", scheme: scheme, height: 160)
    }

    /// The line of a walk cut at its limit, under the synced count.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func macCopyNoticeIncomplete(scheme: ColorScheme) throws {
        let change = MacCopyChange(
            runId: "run_1", count: 0, paths: [], synced: 2, incomplete: true)
        let notice = try #require(MacCopyNotice(change: change))
        #expect(notice.incompleteLine != nil)
        let view = MacCopyNoticeLine(notice: notice, onTake: { _ in nil })
            .frame(width: 560, alignment: .leading)
            .padding(16)
        try write(view, name: "runs-mac-copy-incomplete", scheme: scheme, height: 100)
    }
}
