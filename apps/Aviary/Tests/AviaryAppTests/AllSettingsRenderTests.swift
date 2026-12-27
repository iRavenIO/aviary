import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

private final class LockedRowsClient: RunSettingsClient, @unchecked Sendable {
    func runSettings(runId: String) async throws -> RunSettingsReply {
        RunSettingsReply(
            runId: runId,
            rows: [
                RunSettingRow(
                    key: "run.network.mode", value: "allowlist", level: .policy, savable: false,
                    locked: true, policyId: "acme-baseline", policyVersion: 3),
                RunSettingRow(key: "run.vm.cpus", value: "4", level: .global, savable: true),
                RunSettingRow(
                    key: "run.vm.memory", value: "8GB", level: .project, savable: true,
                    limits: RunSettingLimits(minimum: 1, maximum: 16),
                    policyId: "acme-baseline", policyVersion: 3),
            ])
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        throw AviaryError(.invalidState, message: "not saved")
    }
}

private final class FixedRowsClient: RunSettingsClient, @unchecked Sendable {
    let rows: [RunSettingRow]
    init(rows: [RunSettingRow]) { self.rows = rows }

    func runSettings(runId: String) async throws -> RunSettingsReply {
        RunSettingsReply(runId: runId, rows: rows)
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        throw AviaryError(.invalidState, message: "not saved")
    }
}

@MainActor
private struct NoFolderPicker: FolderPicking {
    func pickFolders() async -> [String] { [] }
}

/// The "All settings" tab without and with a policy, and
/// a locked row of the run's Settings tab, to `.build/render/`.
@MainActor @Suite struct AllSettingsRenderTests {
    private func write(_ view: some View, name: String, scheme: ColorScheme, height: CGFloat)
        throws
    {
        try RunPicture.write(
            view, name: name, scheme: scheme, size: CGSize(width: 900, height: height))
    }

    private static let plain: [ConfigKeyRow] = [
        ConfigKeyRow(
            path: "run.network.mode", title: "Mode", group: "Network",
            help: "How the run reaches the network.", value: "allowlist", source: .default),
        ConfigKeyRow(
            path: "run.vm.cpus", title: "CPUs", group: "Virtual machine",
            help: "How many processor cores a run's VM gets.", value: "4", source: .global),
        ConfigKeyRow(
            path: "advanced.logLevel", title: "Log level", group: "Advanced",
            help: "How much the daemon writes to its log.", value: nil, source: .default),
        ConfigKeyRow(
            path: "run.network.blockCountries", title: "Blocked countries", group: "Firewall",
            help: "Countries the run cannot reach.", values: ["KP", "RU"], source: .project),
    ]

    private static let withPolicy: [ConfigKeyRow] = [
        ConfigKeyRow(
            path: "run.network.mode", title: "Mode", group: "Network",
            help: "How the run reaches the network.", value: "allowlist", source: .policy,
            locked: true, policyId: "acme-baseline", policyVersion: 3),
        ConfigKeyRow(
            path: "run.vm.memory", title: "Memory", group: "Virtual machine",
            help: "How much memory a run's VM gets.", value: "8GB", source: .policyDefault,
            policyId: "acme-baseline", policyVersion: 3,
            limits: RunSettingLimits(minimum: 1, maximum: 16)),
        ConfigKeyRow(
            path: "run.vm.cpus", title: "CPUs", group: "Virtual machine",
            help: "How many processor cores a run's VM gets.", value: "4", source: .global),
        ConfigKeyRow(
            path: "advanced.logLevel", title: "Log level", group: "Advanced",
            help: "How much the daemon writes to its log.", value: "info", source: .policy,
            locked: true, policyId: "acme-baseline", policyVersion: 3),
    ]

    @Test func aSettingThatCannotBeUsedIsNotListed() {
        let unused = ConfigKeyRow(
            path: "run.agent.importSettings", title: "Import settings", group: "Agent",
            help: "Not used in this version. True is refused.", value: "false", source: .default)
        #expect(
            AllSettingsModel(rows: Self.plain + [unused]).groups
                == AllSettingsModel(rows: Self.plain).groups)
    }

    @Test func groupsAndWords() {
        let groups = AllSettingsModel(rows: Self.plain).groups
        #expect(groups.map(\.name) == ["Virtual machine", "Network", "Firewall", "Advanced"])
        #expect(groups[0].rows.count == 1)
        #expect(AllSettingsText.value(Self.plain[2]) == "Not set")
        #expect(AllSettingsText.value(Self.plain[3]) == "KP, RU")
        #expect(AllSettingsText.policy(Self.plain[0]) == nil)
        #expect(
            AllSettingsText.policy(Self.withPolicy[0]) == "Set by policy acme-baseline, version 3")
        #expect(AllSettingsText.source(.policyDefault) == "Policy default")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func noPolicy(scheme: ColorScheme) throws {
        let view = AllSettingsSection(model: AllSettingsModel(rows: Self.plain)).padding(16)
        try write(view, name: "all-settings-nopolicy", scheme: scheme, height: 800)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func withPolicy(scheme: ColorScheme) throws {
        let view = AllSettingsSection(model: AllSettingsModel(rows: Self.withPolicy)).padding(16)
        try write(view, name: "all-settings-policy", scheme: scheme, height: 800)
        try D3PagesRenderTests.drawStates(view, "settings-all", scheme, height: 900)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func runSettingsLocked(scheme: ColorScheme) async throws {
        let model = RunSettingsModel(
            runId: "run_1", projectPath: "/Users/someone/Projects/app",
            client: LockedRowsClient(), cpuRange: 1...10, memoryRange: 1...64)
        await model.load()
        let items = model.sections(choices: RunSettingChoices()).flatMap(\.items)
        let locked = items.first { $0.key == .networkMode }
        #expect(locked?.locked == true)
        #expect(locked?.control == .readOnly)
        #expect(locked?.level == "Policy")
        #expect(locked?.policyText == "Set by policy acme-baseline, version 3")
        let memory = items.first { $0.key == .vmMemory }
        #expect(memory?.policyText == "Limited by policy acme-baseline, version 3")
        let view = RunSettingsTab(model: model, picker: NoFolderPicker()).padding(16)
        try write(view, name: "run-settings-locked", scheme: scheme, height: 900)
    }

    /// The controls offer only what the policy allows.
    @Test func controlsFollowTheNarrowedLimits() async throws {
        let model = RunSettingsModel(
            runId: "run_1", projectPath: "/Users/someone/Projects/app",
            client: FixedRowsClient(rows: [
                RunSettingRow(
                    key: "run.vm.cpus", value: "3", level: .project, savable: true,
                    limits: RunSettingLimits(minimum: 2, maximum: 4)),
                RunSettingRow(
                    key: "run.network.mode", value: "allowlist", level: .project, savable: true,
                    limits: RunSettingLimits(choices: ["allowlist", "blocked"])),
            ]),
            cpuRange: 1...10, memoryRange: 1...64)
        await model.load()
        let items = model.sections(choices: RunSettingChoices()).flatMap(\.items)
        let cpus = try #require(items.first { $0.key == .vmCpus })
        guard case .stepper(let range, _, _, _) = cpus.control else {
            Issue.record("the CPUs row is not a stepper")
            return
        }
        #expect(range == 2...4)
        model.setDraft(.vmCpus, 8)
        guard
            case .stepper(_, _, let drafted, _)? = model.sections(choices: RunSettingChoices())
                .flatMap(\.items).first(where: { $0.key == .vmCpus })?.control
        else {
            Issue.record("the CPUs row is not a stepper")
            return
        }
        #expect(drafted == 4)
        let mode = try #require(items.first { $0.key == .networkMode })
        guard case .picker(let options, _) = mode.control else {
            Issue.record("the mode row is not a picker")
            return
        }
        #expect(Set(options.map(\.id)) == ["allowlist", "blocked"])
    }

    /// Only a forced row says "Set by policy".
    @Test func theCaptionNamesWhatThePolicyDid() {
        func line(locked: Bool = false, isDefault: Bool = false, limited: Bool = false) -> String? {
            RunSettingsText.policyLine(
                id: "acme", version: 2, locked: locked, isDefault: isDefault, limited: limited)
        }
        #expect(line(locked: true) == "Set by policy acme, version 2")
        #expect(line(isDefault: true) == "Default from policy acme, version 2")
        #expect(line(limited: true) == "Limited by policy acme, version 2")
        #expect(line() == "Policy acme, version 2")
        let row = ConfigKeyRow(
            path: "run.vm.cpus", title: "CPUs", group: "Virtual machine", help: "", value: "4",
            source: .global, policyId: "acme", policyVersion: 2)
        #expect(AllSettingsText.policy(row) == "Policy acme, version 2")
    }
}
