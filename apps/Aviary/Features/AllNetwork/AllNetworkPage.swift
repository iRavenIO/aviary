import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Network page, top to bottom: the title
/// row with "Network rules", the map of the loaded hosts, the filters by time, agent and
/// project, the chips All, Allowed and Blocked, then one row per host, the newest first, 20 a
/// page with more on scroll. A click on a place of the map limits the hosts to it; a hovered
/// host leaves only its places on the map; a click on a host opens its requests
/// (`HostDetailSheet`). The page asks for the first page when it appears; it has no timer and
/// its map is not live.
struct AllNetworkPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    let model: AllNetworkModel
    /// The run events, for the detail of a request; nil when the app has no daemon to ask.
    var events: (any EventsClient)?
    /// The detail's loader of requests and long text.
    var loader: (any EventBlobLoading)?
    /// Opens a page of the sidebar; "Network rules" opens Settings.
    var openRules: () -> Void = {}
    /// Opens New Run, for the button of the empty page.
    var newRun: () -> Void = {}
    /// The host whose requests are open.
    @State private var openHost: HostRequestsModel?

    init(
        model: AllNetworkModel, events: (any EventsClient)? = nil,
        loader: (any EventBlobLoading)? = nil, newRun: @escaping () -> Void = {},
        openRules: @escaping () -> Void = {}
    ) {
        self.newRun = newRun
        self.model = model
        self.events = events
        self.loader = loader
        self.openRules = openRules
    }

    static let subtitle = "The hosts the runs of all agents reached, newest first."
    static let loadingSentence = "Loading the requests of all runs."
    static let emptyTitle = "No requests yet"
    static let emptyMessage =
        "Every host a run reaches is listed here, allowed or blocked. No run made a request in this time: start one, or choose a longer time."
    static let emptyFilteredMessage =
        "No host matches these filters. Choose another agent, project, time or place."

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
        .sheet(isPresented: hostShown) {
            if let openHost {
                HostDetailSheet(
                    model: openHost, events: events, loader: loader,
                    onClose: { self.openHost = nil })
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Network", subtitle: Self.subtitle) {
                Button("Network rules", action: openRules)
                    .buttonStyle(.secondaryPill)
                    .accessibilityHint("Opens Settings, where the network rules are.")
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoading))
                    .disabled(model.isLoading)
            }
            if model.hasMap {
                NetworkMapSection(model: model, live: false)
            }
            if let unplaced = model.unplacedBlockedText {
                Text(verbatim: unplaced)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            filters
            if serviceReachable, let error = model.errorText, !model.hosts.isEmpty {
                ResultLine(text: error, tone: .failure, kept: "The hosts read before are kept.")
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
                    options: [(ActivityPage.allId, "All projects")]
                        + projectChips.map { ($0, projectNames.shown($0)) },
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

    private var projectNames: ProjectNames { ProjectNames(model.projectChoices) }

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
            if !model.hasLoaded {
                ContentShape(sentence: Self.loadingSentence) { sampleTable }
            } else if let error = model.errorText, serviceReachable {
                ProblemStateView(
                    .failed, title: "The requests could not be read", message: error,
                    kept: "The runs and their requests are kept.", actionTitle: "Try again",
                    busy: model.isLoading
                ) { Task { await model.refresh() } }
                .fillsPage()
            } else if hasFilter {
                ProblemStateView.nothingFound(
                    message: Self.emptyFilteredMessage, actionTitle: "Show all hosts",
                    onClear: clearFilters
                )
                .fillsPage()
            } else {
                EmptyStateView(
                    symbol: Tokens.Icons.Thing.network.symbol, title: Self.emptyTitle,
                    message: Self.emptyMessage, actionTitle: "New Run", action: newRun
                )
                .fillsPage()
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                HostTableHead()
                ForEach(model.hosts) { row in
                    ListRowLine()
                    Button {
                        openHost = model.requestsModel(for: row)
                    } label: {
                        HostRow(row: row)
                    }
                    .buttonStyle(ListRowStyle())
                    .onHover { inside in
                        if inside {
                            model.hoveredHost = row.id
                        } else if model.hoveredHost == row.id {
                            model.hoveredHost = nil
                        }
                    }
                    .onAppear {
                        // The last row on screen asks for the next page.
                        if row.id == model.hosts.last?.id, model.canLoadMore {
                            Task { await model.loadMore() }
                        }
                    }
                }
            }
            .pageCard()
            if model.canLoadMore {
                Button("Load more") { Task { await model.loadMore() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoadingMore))
                    .disabled(model.isLoadingMore)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// The shape of the table while it loads; nobody sees its words.
    private var sampleTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            HostTableHead()
            ForEach(0..<5, id: \.self) { index in
                ListRowLine()
                Text(verbatim: index.isMultiple(of: 2) ? "api.example.com" : "registry.example.org")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .listRow()
            }
        }
        .pageCard()
    }

    private func clearFilters() {
        model.hostFilter = .all
        model.placeFilter = nil
        Task {
            await model.setAgent(nil)
            await model.setProject(nil)
        }
    }

    private var hostShown: Binding<Bool> {
        Binding(get: { openHost != nil }, set: { if !$0 { openHost = nil } })
    }

    private var hasFilter: Bool {
        model.agentFilter != nil || model.projectFilter != nil || model.hostFilter != .all
            || model.placeFilter != nil
    }
}
