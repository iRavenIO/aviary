import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Activity page (premium plan, task C2), top to bottom: the title row, the totals per
/// agent as tiles, the filters by time, agent and project, then one list of the steps of all
/// runs, newest first, with "Load more" at the end. A click on a row opens its run. The page
/// asks for the first page when it appears; it has no timer.
struct ActivityPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    let model: ActivityModel
    /// Opens a run on the Runs page, as the Dashboard's run table does.
    var openRun: (String) -> Void = { _ in }

    static let subtitle = "The steps of all runs, newest first."
    static let loadingSentence = "Loading the steps of all runs."
    static let emptyTitle = "No steps yet"
    static let emptyMessage =
        "No run has a step in this time. Start a run, or choose a longer time."
    static let emptyFilteredMessage =
        "No step matches these filters. Choose another agent, project or time."
    /// The empty id of the "All" chip of the agent and project filters.
    static let allId = ""
    // Spec is silent: how many projects the filter offers as chips; the current one is kept.
    static let projectChipCount = 8

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await model.refresh() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Activity", subtitle: Self.subtitle) {
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoading))
                    .disabled(model.isLoading)
            }
            .padding(.bottom, Tokens.Spacing.s)
            if !model.totalTexts.isEmpty {
                StatTileRow(model.totalTexts.map(Self.tile))
            }
            filters
            if serviceReachable, let error = model.errorText {
                ResultLine(text: error, tone: .failure)
            }
            list
        }
        .pageColumn()
    }

    // MARK: Totals

    static func tile(_ total: ActivityTotalText) -> StatTileItem {
        StatTileItem(
            RunsRowMapper.agentName(total.agentId), value: total.value, detail: total.detail,
            symbol: "person.crop.circle", tint: .pink)
    }

    // MARK: Filters

    private var filters: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            FilterChips(
                options: ActivityTimeRange.allCases.map { ($0, $0.title) },
                selection: Binding(
                    get: { model.timeRange },
                    set: { choose(range: $0) }))
            if !model.agentChoices.isEmpty {
                FilterChips(
                    options: [(Self.allId, "All agents")]
                        + model.agentChoices.map { ($0, RunsRowMapper.agentName($0)) },
                    selection: Binding(
                        get: { model.agentFilter ?? Self.allId },
                        set: { choose(agent: $0) }))
            }
            if !model.projectChoices.isEmpty {
                FilterChips(
                    options: [(Self.allId, "All projects")] + projectChips.map { ($0, $0) },
                    selection: Binding(
                        get: { model.projectFilter ?? Self.allId },
                        set: { choose(project: $0) }))
            }
        }
    }

    private func choose(range: ActivityTimeRange) {
        Task { await model.setTimeRange(range) }
    }

    private func choose(agent id: String) {
        Task { await model.setAgent(id.isEmpty ? nil : id) }
    }

    private func choose(project id: String) {
        Task { await model.setProject(id.isEmpty ? nil : id) }
    }

    /// The first projects by name, and the current one when it is not among them.
    private var projectChips: [String] {
        var chips = Array(model.projectChoices.prefix(Self.projectChipCount))
        if let current = model.projectFilter, !chips.contains(current) { chips.append(current) }
        return chips
    }

    // MARK: List

    @ViewBuilder private var list: some View {
        if model.rows.isEmpty {
            if model.isLoading || !model.hasLoaded {
                LoadingStateView(sentence: Self.loadingSentence)
            } else if model.errorText == nil || !serviceReachable {
                EmptyStateView(
                    symbol: "waveform.path.ecg", tint: .pink, title: Self.emptyTitle,
                    message: hasFilter ? Self.emptyFilteredMessage : Self.emptyMessage)
            }
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(model.rows) { row in
                    Button {
                        openRun(row.runId)
                    } label: {
                        ActivityRowView(row: row)
                    }
                    .buttonStyle(.plain)
                }
            }
            if model.canLoadMore {
                Button("Load more") { Task { await model.loadMore() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoadingMore))
                    .disabled(model.isLoadingMore)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var hasFilter: Bool { model.agentFilter != nil || model.projectFilter != nil }
}

/// One step of the Activity list (C64): the time, the step's type badge, then two chips, the
/// agent kind in the agent's colour and the session name, then the step's text.
struct ActivityRowView: View {
    let row: ActivityRow

    private var type: TimelineType {
        Tokens.timelineType(word: row.step.badgeType) ?? Tokens.timelineTypes[0]
    }

    /// The session's name: the run's own title, or the agent and project when it has none.
    var sessionName: String {
        guard let title = row.runTitle, !title.isEmpty else {
            return RunTitle.title(
                agent: RunsRowMapper.agentName(row.agentId), project: row.projectId)
        }
        return title
    }

    /// Spec is silent: the widest the session chip grows before its name is cut.
    static let sessionChipWidth = 220.0

    /// The widest time: a day before today. The font is monospaced, so any day and month of
    /// the same length is as wide.
    static let timeForms = ["28 Dec 23:59:59"]
    /// Every word a step's badge can show.
    static let badgeWords = Array(Set(EventKind.allCases.map { EventRows.badge(for: $0).word }))
        .sorted()
    /// The names of the agents Aviary knows: the bundled catalog (premium plan F6b) and the
    /// three the spec spells out (4.3), each once.
    static let agentNames = Array(
        Set(
            (RunsRowMapper.catalog.map(\.id) + ["claude-code", "codex", "droid"])
                .map(RunsRowMapper.agentName))
    ).sorted()

    /// The shown view over hidden copies of the other forms, so the column is as wide as the
    /// widest of them (or as the shown one, when it is wider still).
    static func column<Content: View>(
        _ forms: [String], shown: String, @ViewBuilder content: @escaping (String) -> Content
    ) -> some View {
        ZStack(alignment: .leading) {
            ForEach(forms, id: \.self) { content($0).hidden() }
            content(shown)
        }
        .accessibilityHidden(true)
    }

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            // The three columns are as wide as their widest form, so the rows line up.
            Self.column(Self.timeForms, shown: row.timeText) { text in
                Text(verbatim: text)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Self.column(Self.badgeWords, shown: row.step.badgeWord) { word in
                TypeBadge(type, word: word)
            }
            Self.column(Self.agentNames, shown: RunsRowMapper.agentName(row.agentId)) { name in
                AgentBadge(name, colour: RunsRowMapper.agentColor(row.agentId))
            }
            AgentBadge(sessionName, colour: Color.av.textSecondary)
                // As wide as the name needs, at most `sessionChipWidth`; a longer name is cut.
                .frame(maxWidth: Self.sessionChipWidth, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Text(verbatim: row.step.summary)
                .avStyle("body")
                .foregroundStyle(
                    row.step.isError ? Color.av.stateFailed : Color.av.textPrimary
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
            Spacer(minLength: 0)
        }
        .rowCardFrame()
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(row.timeText), \(RunsRowMapper.agentName(row.agentId)), "
                + "\(row.step.badgeWord.lowercased()), \(row.step.summary). \(sessionName)"
        )
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the run.")
    }
}
