import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The newest runs of the Dashboard as a table (ruling H4): project, agent, state, start,
/// duration, size and the changes to review, one run per row, a click on a row opens it.
/// `full` adds the duration and size columns; the page drops them when the width is short.
/// The run list carries no token total and no model, so the table has neither.
struct DashboardRunTable: View {
    let runs: [RunSummary]
    let now: Date
    let chip: (RunSummary) -> RunChangeChip
    let full: Bool
    let onOpen: (RunSummary) -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            ForEach(runs, id: \.id) { run in
                Divider().overlay(Color.av.separator)
                row(run)
            }
        }
    }

    // MARK: Columns

    private var header: some View {
        HStack(spacing: Tokens.Spacing.m) {
            Color.clear.frame(width: Tokens.StatusSquareMetrics.size, height: 1)
            Text("Project").projectColumn()
            Text("Agent").fixedColumn(DashboardTableMetrics.agent)
            Text("State").fixedColumn(DashboardTableMetrics.state)
            Text("Started").fixedColumn(DashboardTableMetrics.started)
            if full {
                Text("Duration").fixedColumn(DashboardTableMetrics.duration)
                Text("Size").fixedColumn(DashboardTableMetrics.size)
            }
            Text("Changes").fixedColumn(DashboardTableMetrics.changes)
        }
        .avStyle("caption")
        .foregroundStyle(Color.av.textTertiary)
        .lineLimit(1)
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.bottom, Tokens.Spacing.xs)
        .accessibilityHidden(true)
    }

    private func row(_ run: RunSummary) -> some View {
        let state = AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
        let runChip = chip(run)
        return Button {
            onOpen(run)
        } label: {
            HStack(spacing: Tokens.Spacing.m) {
                StatusSquare(state: state, agent: RunsRowMapper.agentColor(run.agentId))
                VStack(alignment: .leading, spacing: 0) {
                    Text(run.projectId)
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                    if let title = run.title, !title.isEmpty {
                        Text(title)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                    }
                }
                .lineLimit(1)
                .projectColumn()
                agentBadge(run.agentId).fixedColumn(DashboardTableMetrics.agent)
                Text(Self.stateText(run))
                    .avStyle("body")
                    .foregroundStyle(
                        run.state == .running ? Color.av.stateRunning : Color.av.textSecondary
                    )
                    .fixedColumn(DashboardTableMetrics.state)
                cell(started(run)).fixedColumn(DashboardTableMetrics.started)
                if full {
                    cell(Formatting.runDuration(run, now: now) ?? "")
                        .fixedColumn(DashboardTableMetrics.duration)
                    cell(run.diskBytes.map { Formatting.byteSize($0) } ?? "")
                        .fixedColumn(DashboardTableMetrics.size)
                }
                changeCell(runChip).fixedColumn(DashboardTableMetrics.changes)
            }
            .lineLimit(1)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .frame(minHeight: Tokens.RowHeight.sidebarActiveRun)
            .modifier(DashboardRowHover())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(run, chip: runChip))
        .accessibilityHint("Opens the run.")
    }

    private func cell(_ text: String) -> some View {
        Text(text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .monospacedDigit()
    }

    @ViewBuilder private func changeCell(_ chip: RunChangeChip) -> some View {
        if chip.status == .none {
            Text("")
        } else {
            ChangeStatusChip(
                RunsRowMapper.changeStatus(chip), toReview: chip.toReview, applied: chip.applied)
        }
    }

    private func agentBadge(_ id: String) -> some View {
        AgentBadge(RunsRowMapper.agentName(id), colour: RunsRowMapper.agentColor(id))
    }

    // MARK: Words

    /// The state word; a paused run on standby says so (E82).
    static func stateText(_ run: RunSummary) -> String {
        if run.state == .paused, run.standby == true { return "On standby" }
        return DashboardPage.stateWord(run.state)
    }

    private func started(_ run: RunSummary) -> String {
        guard let startedAt = run.startedAt else { return "Not yet" }
        return RunRowText.age(now.timeIntervalSince(Formatting.date(from: startedAt)))
    }

    private func spoken(_ run: RunSummary, chip: RunChangeChip) -> String {
        var parts = [
            RunTitle.title(agent: RunsRowMapper.agentName(run.agentId), project: run.projectId),
            Self.stateText(run), "started " + started(run),
        ]
        if let duration = Formatting.runDuration(run, now: now) {
            parts.append("duration " + duration)
        }
        if let size = run.diskBytes { parts.append(Formatting.byteSize(size) + " on disk") }
        parts.append(RunsRowMapper.changeText(chip))
        return parts.joined(separator: ", ")
    }
}

/// A row of the table lights up under the pointer (design refresh plan, section 3.4) with
/// the row card's quiet fill and radius, and keeps the table's own density.
private struct DashboardRowHover: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
        content
            .background(hovered ? Color.av.rowHover : Color.clear, in: shape)
            .contentShape(shape)
            .onHover { hovered = $0 }
            .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
    }
}

/// Widths of the Dashboard's run table.
enum DashboardTableMetrics {
    // Spec is silent: the column widths. Each holds its longest value at the body size
    // ("Interrupted", "Claude Code", "12h 05m", "999.9 GB", "12 to review").
    static let project = 160.0
    static let agent = 104.0
    static let state = 96.0
    static let started = 76.0
    static let duration = 80.0
    static let size = 76.0
    static let changes = 128.0
    // Spec is silent: how far a column other than the project grows in a wide page.
    static let growth = 1.8
}

extension View {
    /// A column of at least `width`, which grows with a wide table up to
    /// `DashboardTableMetrics.growth` times that, so the columns spread over a wide page. The
    /// frame, not the text, sets how far it grows, so every row lines up with the header.
    fileprivate func fixedColumn(_ width: CGFloat) -> some View {
        frame(
            minWidth: width, idealWidth: width, maxWidth: width * DashboardTableMetrics.growth,
            alignment: .leading)
    }

    fileprivate func projectColumn() -> some View {
        frame(
            minWidth: DashboardTableMetrics.project, idealWidth: DashboardTableMetrics.project,
            maxWidth: .infinity, alignment: .leading)
    }
}
