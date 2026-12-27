import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The notice of the Mac sync and the switch in the run's settings.
@Suite struct MacSyncNoticeTests {
    static let run = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"

    private func event(_ change: MacCopyChange, id: Int = 1) -> Event {
        var event = change.event(at: Int64(id))!
        event.id = id
        return event
    }

    @Test func aSyncedCountAloneIsANotice() throws {
        let change = MacCopyChange(runId: Self.run, count: 0, paths: [], synced: 3)
        let shown = try #require(MacCopyNotice.latest(in: [event(change)]))
        #expect(shown.syncedLine == "Synced from the Mac: 3 files")
        #expect(shown.count == 0)
        #expect(shown.conflicts.isEmpty)
    }

    @Test func oneFileIsSingular() throws {
        let shown = try #require(
            MacCopyNotice(change: MacCopyChange(runId: Self.run, count: 0, paths: [], synced: 1)))
        #expect(shown.syncedLine == "Synced from the Mac: 1 file")
    }

    @Test func conflictsAreListedAndLeftOutOfTheOtherFiles() throws {
        let change = MacCopyChange(
            runId: Self.run, count: 2,
            paths: [.init(folder: "/p", path: "a.txt"), .init(folder: "/p", path: "b.txt")],
            synced: 4, conflicts: ["/p/a.txt"])
        let shown = try #require(MacCopyNotice(change: change))
        #expect(shown.conflicts == ["/p/a.txt"])
        #expect(shown.count == 1)
        #expect(shown.paths == ["/p/b.txt"])
        #expect(shown.syncedLine == "Synced from the Mac: 4 files")
    }

    @Test func nothingSyncedNoConflictAndCountZeroClearsTheNotice() {
        let change = MacCopyChange(runId: Self.run, count: 0, paths: [])
        #expect(MacCopyNotice(change: change) == nil)
    }

    /// A walk cut at its limit is said, even with nothing else to say.
    @Test func aCutWalkSaysSomeFilesWereNotChecked() throws {
        let cut = MacCopyChange(runId: Self.run, count: 0, paths: [], incomplete: true)
        let shown = try #require(MacCopyNotice(change: cut))
        #expect(
            shown.incompleteLine
                == "Some files were not checked: the project is too large to watch fully.")
        let whole = MacCopyChange(runId: Self.run, count: 0, paths: [], synced: 1)
        #expect(try #require(MacCopyNotice(change: whole)).incompleteLine == nil)
    }

    @MainActor @Test func theSwitchFollowsTheSavedValueAndSavesTrueOrFalse() async {
        var rows = sampleSettingRows()
        rows.append(
            RunSettingRow(
                key: "run.filesystem.syncFromMac", value: "true", level: .default, savable: true))
        let client = FakeRunSettingsClient(rows: rows)
        let model = RunSettingsModel(
            runId: "r1", projectPath: "/Users/me/project", client: client, cpuRange: 1...10,
            memoryRange: 1...64)
        await model.load()
        let item = model.sections(choices: RunSettingChoices()).flatMap(\.items)
            .first { $0.key == .filesystemSyncFromMac }
        #expect(item?.control == .toggle(isOn: true))
        #expect(item?.value == "On")
        await model.save(.filesystemSyncFromMac, value: "false")
        #expect(client.saves.last?.key == "run.filesystem.syncFromMac")
        #expect(client.saves.last?.value == "false")
    }

    /// The subagents setting is a switch, and not set shows as on.
    @MainActor @Test func theSubagentsSwitchShowsNotSetAsOnAndSavesTrueOrFalse() async {
        for (value, isOn, text) in [
            (nil, true, "On"), ("true", true, "On"), ("false", false, "Off"),
        ]
            as [(String?, Bool, String)]
        {
            var rows = sampleSettingRows()
            rows.append(
                RunSettingRow(
                    key: "run.agent.subagents", value: value, level: .default, savable: true))
            let client = FakeRunSettingsClient(rows: rows)
            let model = RunSettingsModel(
                runId: "r1", projectPath: "/Users/me/project", client: client, cpuRange: 1...10,
                memoryRange: 1...64)
            await model.load()
            let item = model.sections(choices: RunSettingChoices()).flatMap(\.items)
                .first { $0.key == .agentSubagents }
            #expect(item?.control == .toggle(isOn: isOn))
            #expect(item?.value == text)
            await model.save(.agentSubagents, value: "false")
            #expect(client.saves.last?.key == "run.agent.subagents")
            #expect(client.saves.last?.value == "false")
        }
    }

    /// The fold setting is a choice of three; not set shows as Off.
    @MainActor @Test func theFoldChoiceShowsNotSetAsOffAndSavesTheWord() async {
        for (value, shown) in [(nil, "Off"), ("rules", "Rules"), ("model", "Model")]
            as [(String?, String)]
        {
            var rows = sampleSettingRows()
            rows.append(
                RunSettingRow(
                    key: "run.agent.fold", value: value, level: .default, savable: true))
            let client = FakeRunSettingsClient(rows: rows)
            let model = RunSettingsModel(
                runId: "r1", projectPath: "/Users/me/project", client: client, cpuRange: 1...10,
                memoryRange: 1...64)
            await model.load()
            let item = model.sections(choices: RunSettingChoices()).flatMap(\.items)
                .first { $0.key == .agentFold }
            #expect(item?.value == shown)
            guard case .picker(let options, let selection)? = item?.control else {
                Issue.record("not a picker")
                continue
            }
            #expect(options.map(\.id) == ["off", "rules", "model"])
            #expect(selection == (value ?? "off"))
            await model.save(.agentFold, value: "model")
            #expect(client.saves.last?.key == "run.agent.fold")
            #expect(client.saves.last?.value == "model")
        }
    }
}
