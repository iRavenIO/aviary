import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The left column of the session page (rulings E14, E67): search and filters at the top, then
/// the runs as short rows. The open run's row has a disclosure that shows the change chip, the
/// Info rows and the actions.
struct RunListColumn: View {
    let runs: [RunSummary]
    let openID: String?
    let now: Date
    @Binding var searchText: String
    @Binding var filter: RunFilter
    /// Shown instead of the rows when the list is empty; nil when there are no runs at all.
    var emptyMessage: String?
    let chip: (RunSummary) -> RunChangeChip
    let duration: (RunSummary) -> String?
    let onSelect: (RunSummary) -> Void
    let onReview: (RunSummary) -> Void
    let onStop: (RunSummary) -> Void
    @State private var disclosed = true

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            searchField
            FilterChips(
                options: RunFilter.allCases.map { (id: $0, title: $0.title) },
                selection: $filter)
            if runs.isEmpty, let emptyMessage {
                Text(emptyMessage)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
            rows
        }
    }

    private var searchField: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.av.textTertiary)
            TextField("Search runs\u{2026}", text: $searchText)
                .textFieldStyle(.plain)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .frame(height: 32)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
        .padding(.trailing, Tokens.Spacing.m)
        .accessibilityLabel("Search runs")
    }

    private var rows: some View {
        AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(runs, id: \.id) { run in
                    VStack(alignment: .leading, spacing: 0) {
                        RunCompactRow(
                            run: run, now: now, selected: run.id == openID,
                            disclosed: run.id == openID ? $disclosed : nil
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(run) }
                        if run.id == openID, disclosed {
                            RunDisclosure(
                                run: run, duration: duration(run), chip: chip(run),
                                onReview: { onReview(run) }, onStop: { onStop(run) })
                        }
                    }
                }
            }
            .padding(.trailing, Tokens.Spacing.m)
        }
    }
}

/// A run as two short lines: the agent and project, then the state and its time.
struct RunCompactRow: View {
    let run: RunSummary
    let now: Date
    let selected: Bool
    var disclosed: Binding<Bool>?

    var body: some View {
        let row = RunsRowMapper.model(run, now: now)
        HStack(alignment: .top, spacing: Tokens.Spacing.s) {
            StatusSquare(state: row.state, agent: row.agentColor)
                .padding(.top, Tokens.Spacing.xs)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.agentName)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                Text(
                    RunRowText.subtitle(
                        state: row.state, elapsed: row.elapsed, endedAgo: row.endedAgo)
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                Text(row.projectName)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let disclosed {
                Button {
                    disclosed.wrappedValue.toggle()
                } label: {
                    Image(systemName: disclosed.wrappedValue ? "chevron.down" : "chevron.right")
                        .foregroundStyle(Color.av.textSecondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    disclosed.wrappedValue ? "Hide run details" : "Show run details")
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.s)
        .background(
            selected ? Color.av.accentMuted : Color.clear,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.pill)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(row.agentName), \(row.projectName)")
    }
}

/// Under the open run's name: the change chip, the Info rows and the actions.
struct RunDisclosure: View {
    let run: RunSummary
    let duration: String?
    let chip: RunChangeChip
    let onReview: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            if RunsRowMapper.hasChanges(chip) {
                ChangeStatusChip(
                    RunsRowMapper.changeStatus(chip), toReview: chip.toReview,
                    applied: chip.applied)
            }
            ForEach(rows, id: \.key) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.key)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                    // Plain text only (ruling E11): never markdown, never a link.
                    Text(verbatim: row.value)
                        .font(Font.av(Tokens.textStyle(row.monospaced ? "mono" : "body")))
                        .foregroundStyle(Color.av.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
            actions
        }
        .padding(.leading, Tokens.Spacing.xl + Tokens.Spacing.s)
        .padding(.trailing, Tokens.Spacing.s)
        .padding(.top, Tokens.Spacing.xs)
        .padding(.bottom, Tokens.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rows: [RunInfoRow] {
        let state = AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
        return RunInfoRows.rows(
            for: run, agentName: RunsRowMapper.agentName(run.agentId), stateWord: state.word,
            changeText: RunsRowMapper.changeText(chip), duration: duration)
    }

    private var actions: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if Formatting.isActive(run.state) {
                Button("Stop", role: .destructive, action: onStop)
            }
            if RunsRowMapper.hasChanges(chip) {
                Button("Review", action: onReview)
                    .accessibilityLabel("Review changes of this run")
            }
            Menu {
                if RunsFolder.exists(run.outputFolder) {
                    Button("Show Output Folder") { RunsFolder.reveal(run.outputFolder) }
                }
                Button("Copy Run ID") { RunsFolder.copy(run.id) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("More actions")
        }
        .controlSize(.small)
    }
}
