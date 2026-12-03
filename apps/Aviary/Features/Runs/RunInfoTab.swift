import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The tabs of the run detail in this version.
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

/// The text of a tab when the app has no daemon to ask.
struct RunTabPlaceholder: View {
    var body: some View {
        Text("The record of this run is not available because the daemon is not reachable.")
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
    }
}
