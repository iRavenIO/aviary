import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The newest runs of the Dashboard as a table: project, agent, state, start,
/// duration and the changes to review, one run per row, a click on a row opens it.
/// `columns` says which columns it draws. Each is as wide as its longest value, so nothing in
/// it is cut; the page takes the first set of `DashboardColumn.sets` that has room.
/// The run list carries no token total and no model, so the table has neither. The disk a run
/// takes is in the Runs list.
struct DashboardRunTable: View {
    let runs: [RunSummary]
    let now: Date
    let chip: (RunSummary) -> RunChangeChip
    let columns: [DashboardColumn]
    /// The projects of the page, to say which of them need their code.
    var names = ProjectNames([String]())
    let onOpen: (RunSummary) -> Void
    /// The table's own words as they are shown. Tests pass longer ones.
    var words: (String) -> String = { $0 }

    var body: some View {
        DashboardTableLayout(columns: columns) {
            // The first row: a ground that draws nothing, then the names of the columns.
            Color.clear
            ForEach(columns, id: \.self) { column in
                Text(words(column.name))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
            ForEach(runs, id: \.id) { run in
                rowButton(run)
                ForEach(columns, id: \.self) { column in
                    cell(column, of: run)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    // MARK: Rows

    /// The ground of a row takes the click, the pointer and the keyboard for all its cells.
    private func rowButton(_ run: RunSummary) -> some View {
        Button {
            onOpen(run)
        } label: {
            Color.clear.contentShape(Rectangle())
        }
        .buttonStyle(DashboardRowStyle())
        .help(fullName(run))
        .accessibilityLabel(spoken(run, chip: chip(run)))
        .accessibilityHint("Opens the run.")
    }

    @ViewBuilder private func cell(_ column: DashboardColumn, of run: RunSummary) -> some View {
        switch column {
        case .project: projectCell(run)
        case .agent:
            Text(words(RunsRowMapper.agentName(run.agentId)))
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
        case .state:
            HStack(spacing: Tokens.Spacing.s) {
                RunStateIcon(AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed)
                Text(words(DashboardPage.stateWord(run.state)))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
            }
        case .started: value(words(started(run)))
        case .duration: value(Formatting.runDuration(run, now: now) ?? "")
        case .changes: changeCell(chip(run))
        }
    }

    private func projectCell(_ run: RunSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: names.shown(run.projectId))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            if let title = run.title, !title.isEmpty {
                Text(verbatim: title)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
    }

    private func value(_ text: String) -> some View {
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

    // MARK: Words

    /// The state in full, for VoiceOver and the help of a row: a paused run on standby says so.
    /// The cell has the word of the state alone.
    static func stateText(_ run: RunSummary) -> String {
        if run.state == .paused, run.standby == true { return "On standby" }
        return DashboardPage.stateWord(run.state)
    }

    /// When a run ended, in words: "Ended 1 h ago"; nil for one that is active.
    static func endedText(_ run: RunSummary, now: Date) -> String? {
        guard !Formatting.isActive(run.state), let ended = run.endedAt else { return nil }
        return "Ended " + RunRowText.age(now.timeIntervalSince(Formatting.date(from: ended)))
    }

    /// The project and the title in full, the folder under them, and what the table does not say.
    private func fullName(_ run: RunSummary) -> String {
        let name = [names.shown(run.projectId), run.title].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: ": ")
        let state = run.state == .paused && run.standby == true ? Self.stateText(run) : nil
        return [name, run.cwd, state, Self.endedText(run, now: now)].compactMap { $0 }.filter {
            !$0.isEmpty
        }
        .joined(separator: "\n")
    }

    private func started(_ run: RunSummary) -> String {
        guard let startedAt = run.startedAt else { return "Not yet" }
        return RunRowText.age(now.timeIntervalSince(Formatting.date(from: startedAt)))
    }

    private func spoken(_ run: RunSummary, chip: RunChangeChip) -> String {
        var parts = [
            RunTitle.title(
                agent: RunsRowMapper.agentName(run.agentId), project: names.shown(run.projectId)),
            Self.stateText(run), "started " + started(run),
        ]
        if let duration = Formatting.runDuration(run, now: now) {
            parts.append("duration " + duration)
        }
        parts.append(RunsRowMapper.changeText(chip))
        return parts.joined(separator: ", ")
    }
}

/// The columns of the Dashboard's run table, from left to right.
enum DashboardColumn: CaseIterable, Hashable, Sendable {
    case project, agent, state, started, duration, changes

    var name: String {
        switch self {
        case .project: "Project"
        case .agent: "Agent"
        case .state: "State"
        case .started: "Started"
        case .duration: "Duration"
        case .changes: "Changes"
        }
    }

    /// Whether the column holds numbers, which end at one line at the right.
    var isNumber: Bool { self == .duration }

    /// What a narrow table leaves out, in this order. The four main columns
    /// always stay.
    static let dropOrder: [DashboardColumn] = [.duration, .started]

    /// The sets of columns the page tries, the widest first.
    static let sets: [[DashboardColumn]] = (0...dropOrder.count).map { count in
        allCases.filter { !dropOrder.prefix(count).contains($0) }
    }
}

/// Sizes of the Dashboard's run table.
enum DashboardTableMetrics {
    // How much of a long project name or title counts for the width a table
    // needs. A longer one is shortened, and stands in full under the pointer.
    static let projectLeast = 120.0
    static let projectMost = 240.0
    // The project's column takes twice the free width of another one.
    static let projectShare = 2.0
}

/// Places the cells of the run table. Per row it takes a ground, which gets the whole row, and
/// then one view for each column. A column is as wide as its widest cell; the free width goes to
/// all columns. Asked for its ideal size it answers what the columns need, so
/// `ViewThatFits` takes it only where all of them fit.
struct DashboardTableLayout: Layout {
    let columns: [DashboardColumn]

    struct Measured {
        var widths: [CGFloat]
        var heights: [CGFloat]
    }

    private static let gap = Tokens.Spacing.m
    /// How far the ground of a row reaches past the words, which begin at the card's inner edge.
    static let reach = Tokens.Spacing.s

    private var fixedSpace: CGFloat { CGFloat(max(0, columns.count - 1)) * Self.gap }

    func makeCache(subviews: Subviews) -> Measured {
        let stride = columns.count + 1
        var widths = [CGFloat](repeating: 0, count: columns.count)
        var heights: [CGFloat] = []
        for row in 0..<(subviews.count / stride) {
            var tallest: CGFloat = 0
            for column in columns.indices {
                let size = subviews[row * stride + 1 + column].sizeThatFits(.unspecified)
                widths[column] = max(widths[column], size.width.rounded(.up))
                tallest = max(tallest, size.height)
            }
            heights.append(
                row == 0
                    ? tallest + Tokens.Spacing.s
                    : max(tallest + 2 * Tokens.Spacing.s, Tokens.RowHeight.row))
        }
        return Measured(widths: widths, heights: heights)
    }

    /// What each column needs: its widest cell, for the project within its bounds.
    static func needed(_ natural: [CGFloat], columns: [DashboardColumn]) -> [CGFloat] {
        zip(columns, natural).map { column, width in
            column == .project
                ? min(
                    max(width, DashboardTableMetrics.projectLeast),
                    DashboardTableMetrics.projectMost)
                : width
        }
    }

    /// The columns' widths in `available`, without the space between them. Together they are
    /// never wider than that: where the need is greater, the project's column gives way.
    static func shared(_ needed: [CGFloat], columns: [DashboardColumn], available: CGFloat)
        -> [CGFloat]
    {
        let free = available - needed.reduce(0, +)
        guard free > 0 else {
            return zip(columns, needed).map { $0 == .project ? max(0, $1 + free) : $1 }
        }
        let shares = columns.map { column -> CGFloat in
            switch column {
            case .project: DashboardTableMetrics.projectShare
            default: 1
            }
        }
        let all = max(shares.reduce(0, +), 1)
        return zip(needed, shares).map { $0 + free * $1 / all }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Measured)
        -> CGSize
    {
        let need = Self.needed(cache.widths, columns: columns).reduce(0, +) + fixedSpace
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? need
        return CGSize(width: width, height: cache.heights.reduce(0, +))
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Measured
    ) {
        let widths = Self.shared(
            Self.needed(cache.widths, columns: columns), columns: columns,
            available: bounds.width - fixedSpace)
        let stride = columns.count + 1
        var y = bounds.minY
        for (row, height) in cache.heights.enumerated() {
            subviews[row * stride].place(
                at: CGPoint(x: bounds.minX - Self.reach, y: y), anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width + 2 * Self.reach, height: height))
            var x = bounds.minX
            // The names of the columns stand on the first row's line, with the room above.
            let middle = row == 0 ? y + (height - Tokens.Spacing.s) / 2 : y + height / 2
            for (column, width) in widths.enumerated() {
                // Numbers end where the widest of their column ends, not at the free width.
                let number = columns[column].isNumber
                subviews[row * stride + 1 + column].place(
                    at: CGPoint(x: number ? x + min(width, cache.widths[column]) : x, y: middle),
                    anchor: number ? .trailing : .leading,
                    proposal: ProposedViewSize(width: width, height: nil))
                x += width + Self.gap
            }
            y += height
        }
    }
}

/// The ground of a row: a line above it, a light under the pointer and the ring of the keyboard
/// focus, inside the row so the card does not cut it.
private struct DashboardRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isFocused) private var focused
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
            configuration.label
                .background(
                    hovered || configuration.isPressed ? Color.av.rowHover : Color.clear, in: shape
                )
                .cardFocusRing(focused, radius: Tokens.Radius.row, inside: true)
                .overlay(alignment: .top) {
                    Color.av.separator.frame(height: PageLayout.cardBorder)
                        .padding(.horizontal, DashboardTableLayout.reach)
                }
                .onHover { hovered = $0 }
                .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
                .focusEffectDisabled()
        }
    }
}
