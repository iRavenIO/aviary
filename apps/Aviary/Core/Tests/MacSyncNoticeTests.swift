import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Next version plan, E6: the notice of the Mac sync and the switch in the run's settings.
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

    /// Stage E review, S2: a walk cut at its limit is said, even with nothing else to say.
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
}
