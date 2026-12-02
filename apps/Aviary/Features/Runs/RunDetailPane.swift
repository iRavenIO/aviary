import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The detail of the selected run (S11): the Info fields that `RunSummary` carries, and the
/// actions that work in the preview. No tabs.
struct RunDetailPane: View {
    let run: RunSummary
    let duration: String?
    var chip: RunChangeChip = .none
    var onReview: () -> Void = {}
    let onStop: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(RunsRowMapper.agentName(run.agentId))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                StatusPill(state: state, agent: RunsRowMapper.agentColor(run.agentId))
                Spacer(minLength: Tokens.Spacing.s)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .foregroundStyle(Color.av.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close details")
            }

            KeyValueTable(rows: rows)

            Spacer(minLength: 0)

            actions
        }
        .padding(Tokens.Spacing.m)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    private var state: AviaryDesignSystem.RunState {
        AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
    }

    /// Only what `RunSummary` carries. Fields it does not have (a start time of a queued run,
    /// an exit code of a live run) are left out.
    private var rows: [KeyValueRow] {
        var rows = [
            KeyValueRow(key: "Run ID", value: run.id, monospaced: true),
            KeyValueRow(key: "Agent", value: RunsRowMapper.agentName(run.agentId)),
            KeyValueRow(key: "Project", value: run.projectId),
            KeyValueRow(key: "Working directory", value: run.cwd, monospaced: true),
        ]
        if let started = run.startedAt {
            rows.append(KeyValueRow(key: "Started", value: Formatting.timestamp(started)))
        }
        if let ended = run.endedAt {
            rows.append(KeyValueRow(key: "Ended", value: Formatting.timestamp(ended)))
        }
        if let duration {
            let live = Formatting.isActive(run.state) ? " (running)" : ""
            rows.append(KeyValueRow(key: "Duration", value: duration + live))
        }
        rows.append(KeyValueRow(key: "Status", value: state.word))
        rows.append(KeyValueRow(key: "Changes", value: RunsRowMapper.changeText(chip)))
        if let code = run.exitCode {
            rows.append(KeyValueRow(key: "Exit code", value: String(code)))
        }
        rows.append(KeyValueRow(key: "Profile", value: run.profile))
        if let folder = run.outputFolder {
            rows.append(KeyValueRow(key: "Output folder", value: folder, monospaced: true))
        }
        return rows
    }

    private var actions: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if Formatting.isActive(run.state) {
                Button("Stop", role: .destructive, action: onStop)
            }
            if RunsRowMapper.hasChanges(chip) {
                // Ruling H27: "Review changes" opens the Review window of this run.
                Button("Review changes", action: onReview)
                    .accessibilityLabel("Review changes of this run")
            }
            if RunsFolder.exists(run.outputFolder) {
                Button("Show Output Folder") { RunsFolder.reveal(run.outputFolder) }
            }
            Button("Copy Run ID") { RunsFolder.copy(run.id) }
        }
        .controlSize(.small)
    }
}
