import AviaryKit
import Foundation

/// One row of the Info tab: a key, a value and whether the value is shown in mono type.
public struct RunInfoRow: Equatable, Sendable {
    public let key: String
    public let value: String
    public let monospaced: Bool

    public init(key: String, value: String, monospaced: Bool = false) {
        self.key = key
        self.value = value
        self.monospaced = monospaced
    }
}

/// The rows of the Info tab, made from a `RunSummary`. A field the run does not have yet (the
/// start of a queued run, the exit code of a live run) gives no row.
public enum RunInfoRows {
    /// The display words are passed in: the agent name and the state word come from the design
    /// layer, which this module does not depend on.
    public static func rows(
        for run: RunSummary, agentName: String, stateWord: String, changeText: String,
        duration: String?
    ) -> [RunInfoRow] {
        var rows = [
            RunInfoRow(key: "Run ID", value: run.id, monospaced: true),
            RunInfoRow(key: "Agent", value: agentName),
            RunInfoRow(key: "Project", value: run.projectId),
            RunInfoRow(key: "Working directory", value: run.cwd, monospaced: true),
        ]
        if let started = run.startedAt {
            rows.append(RunInfoRow(key: "Started", value: Formatting.timestamp(started)))
        }
        if let ended = run.endedAt {
            rows.append(RunInfoRow(key: "Ended", value: Formatting.timestamp(ended)))
        }
        if let duration {
            let live = Formatting.isActive(run.state) ? " (running)" : ""
            rows.append(RunInfoRow(key: "Duration", value: duration + live))
        }
        let ending = run.ending == true ? " (ending)" : ""
        rows.append(RunInfoRow(key: "Status", value: stateWord + ending))
        rows.append(RunInfoRow(key: "Changes", value: changeText))
        if let code = run.exitCode {
            rows.append(RunInfoRow(key: "Exit code", value: String(code)))
        }
        rows.append(RunInfoRow(key: "Profile", value: run.profile))
        // A live run is not measured (ruling E92), so it has no row.
        if !Formatting.isActive(run.state) {
            rows.append(
                RunInfoRow(
                    key: "Disk use",
                    value: DiskUseText.info(bytes: run.diskBytes, apparent: run.diskApparentBytes)))
        }
        if run.cleanedAt != nil {
            rows.append(RunInfoRow(key: DiskUseText.cleanedKey, value: DiskUseText.cleanedValue))
        }
        if let folder = run.outputFolder {
            rows.append(RunInfoRow(key: "Output folder", value: folder, monospaced: true))
        }
        if !run.notes.isEmpty {
            rows.append(RunInfoRow(key: "Notes", value: run.notes.joined(separator: "\n")))
        }
        return rows
    }
}
