import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Network page (premium plan, task C3), top to bottom: the title row with "Network
/// rules", the map of the loaded requests, the filters by time, agent and project, the chips
/// All, Allowed and Blocked, then the hosts, the newest request first, with "Load more" at the
/// end. A click on a place of the map limits the hosts to it. The page asks for the first
/// page when it appears; it has no timer and its map is not live.
struct AllNetworkPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    let model: AllNetworkModel
    /// Opens a page of the sidebar; "Network rules" opens Settings.
    var open: (SidebarPage) -> Void = { _ in }

    static let subtitle = "The hosts the runs of all agents reached, newest first."
    static let loadingSentence = "Loading the requests of all runs."
    static let emptyTitle = "No requests yet"
    static let emptyMessage =
        "No run made a request in this time. Start a run, or choose a longer time."
    static let emptyFilteredMessage =
        "No host matches these filters. Choose another agent, project, time or place."
    static let countNote = "Counts are of the requests loaded so far."

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            if model.geo == nil { model.geo = GeoDataLoader.shared }
            await model.refresh()
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Network", subtitle: Self.subtitle) {
                Button("Network rules") { open(.settings) }
                    .buttonStyle(.secondaryPill)
                    .accessibilityHint("Opens Settings, where the network rules are.")
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoading))
                    .disabled(model.isLoading)
            }
            .padding(.bottom, Tokens.Spacing.s)
            if model.hasMap { NetworkMapSection(model: model, live: false) }
            filters
            if serviceReachable, let error = model.errorText {
                ResultLine(text: error, tone: .failure)
            }
            list
        }
        .pageColumn()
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
                    options: [(ActivityPage.allId, "All agents")]
                        + model.agentChoices.map { ($0, RunsRowMapper.agentName($0)) },
                    selection: Binding(
                        get: { model.agentFilter ?? ActivityPage.allId },
                        set: { choose(agent: $0) }))
            }
            if !model.projectChoices.isEmpty {
                FilterChips(
                    options: [(ActivityPage.allId, "All projects")] + projectChips.map { ($0, $0) },
                    selection: Binding(
                        get: { model.projectFilter ?? ActivityPage.allId },
                        set: { choose(project: $0) }))
            }
            FilterChips(
                options: NetworkHostFilter.allCases.map { ($0, $0.rawValue) },
                selection: Binding(
                    get: { model.hostFilter },
                    set: { model.hostFilter = $0 }))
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
        var chips = Array(model.projectChoices.prefix(ActivityPage.projectChipCount))
        if let current = model.projectFilter, !chips.contains(current) { chips.append(current) }
        return chips
    }

    // MARK: List

    @ViewBuilder private var list: some View {
        if model.hosts.isEmpty {
            if model.isLoading || !model.hasLoaded {
                LoadingStateView(sentence: Self.loadingSentence)
            } else if model.errorText == nil || !serviceReachable {
                EmptyStateView(
                    symbol: "globe", tint: .sky, title: Self.emptyTitle,
                    message: hasFilter ? Self.emptyFilteredMessage : Self.emptyMessage)
            }
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(model.hosts) { AllNetworkHostRowView(row: $0) }
            }
            if model.canLoadMore {
                Text(Self.countNote)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                Button("Load more") { Task { await model.loadMore() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoadingMore))
                    .disabled(model.isLoadingMore)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var hasFilter: Bool {
        model.agentFilter != nil || model.projectFilter != nil || model.hostFilter != .all
            || model.placeFilter != nil
    }
}

/// One host of the Network page: the host, the badges of the agents that reached it, the
/// count of requests, the count of blocked ones in the warning colour, and the time of the
/// newest request.
struct AllNetworkHostRowView: View {
    let row: NetworkHostRow

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: row.host)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            ForEach(row.agentIds, id: \.self) { id in
                AgentBadge(RunsRowMapper.agentName(id), colour: RunsRowMapper.agentColor(id))
            }
            Spacer(minLength: Tokens.Spacing.s)
            Text(verbatim: row.requestsText)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
            if let blocked = row.blockedText {
                Text(verbatim: blocked)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.relaxed)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Text(verbatim: row.lastText)
                .avStyle("mono")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .rowCardFrame()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let agents = row.agentIds.map(RunsRowMapper.agentName).joined(separator: ", ")
        var text = "\(row.host), \(agents), \(row.requestsText)"
        if let blocked = row.blockedText { text += ", \(blocked)" }
        return text + ", last at \(row.lastText)"
    }
}
