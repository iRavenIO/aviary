import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The tabs of the run detail in this version. Timeline and Network need the record of a later
/// version, so they show one sentence.
enum RunDetailTab: String, CaseIterable, Hashable {
    case timeline = "Timeline"
    case network = "Network"
    case info = "Info"
}

/// The Info tab: every field `RunSummary` carries, as a key and value table.
struct RunInfoTab: View {
    let run: RunSummary
    let duration: String?
    let chip: RunChangeChip

    var body: some View {
        KeyValueTable(rows: rows)
    }

    private var rows: [KeyValueRow] {
        let state = AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
        return RunInfoRows.rows(
            for: run, agentName: RunsRowMapper.agentName(run.agentId), stateWord: state.word,
            changeText: RunsRowMapper.changeText(chip), duration: duration
        ).map { KeyValueRow(key: $0.key, value: $0.value, monospaced: $0.monospaced) }
    }
}

/// The text of a tab that has no data yet.
struct RunTabPlaceholder: View {
    var body: some View {
        Text("The record of this run arrives with a later version.")
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
    }
}
