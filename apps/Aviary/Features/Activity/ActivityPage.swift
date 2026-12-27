import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Activity page, top to bottom: the title row, the totals per
/// agent as tiles, the filters by time, agent and project, then one list of the steps of all
/// runs, newest first, with "Load more" at the end. A row reads as a Timeline row and a click
/// opens the same detail as the Timeline; "Open Run" is in its menu. The page
/// asks for the first page when it appears; it has no timer.
struct ActivityPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    let model: ActivityModel
    /// The run events, for the detail; nil when the app has no daemon to ask. A click then
    /// opens the run.
    var events: (any EventsClient)?
    /// The detail's loader of requests and long text.
    var loader: (any EventBlobLoading)?
    /// Opens a run on the Runs page, as the Dashboard's run table does.
    var openRun: (String) -> Void = { _ in }
    /// Opens New Run, for the button of the empty page.
    var newRun: () -> Void = {}
    /// The step whose detail is open.
    @State private var detail: ActivityDetail?

    init(
        model: ActivityModel, events: (any EventsClient)? = nil,
        loader: (any EventBlobLoading)? = nil, newRun: @escaping () -> Void = {},
        openRun: @escaping (String) -> Void = { _ in }
    ) {
        self.newRun = newRun
        self.model = model
        self.events = events
        self.loader = loader
        self.openRun = openRun
    }

    static let subtitle = "The steps of all runs, newest first."
    static let loadingSentence = "Loading the steps of all runs."
    static let emptyTitle = "No steps yet"
    static let emptyMessage =
        "Every step of every run is listed here. No run has a step in this time: start one, or choose a longer time."
    static let emptyFilteredMessage =
        "No step matches these filters. Choose another agent, project or time."
    /// The empty id of the "All" chip of the agent and project filters.
    static let allId = ""
    // How many projects the filter offers as chips; the current one is kept.
    static let projectChipCount = 8

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await model.refresh() }
        .sheet(isPresented: detailShown) { detailSheet }
    }

    // MARK: Detail

    private var detailShown: Binding<Bool> {
        Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })
    }

    @ViewBuilder private var detailSheet: some View {
        if let detail {
            RunEventDetail(
                feed: detail.feed, eventId: detail.eventId,
                ids: model.rows.filter { $0.runId == detail.feed.runId }.map(\.step.id),
                loader: loader, onSelect: { self.detail?.eventId = $0 },
                onClose: { self.detail = nil })
        }
    }

    /// Opens the step's detail, loaded from the events around it; without a daemon, its run.
    private func open(_ row: ActivityRow) {
        guard let events else {
            openRun(row.runId)
            return
        }
        let feed = EventFeed(
            client: AroundEventClient(base: events, eventId: row.step.id), runId: row.runId)
        detail = ActivityDetail(feed: feed, eventId: row.step.id)
        Task { await feed.fetch() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Activity", subtitle: Self.subtitle) {
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoading))
                    .disabled(model.isLoading)
            }
            if !model.totalTexts.isEmpty {
                StatTileRow(model.totalTexts.map(Self.tile))
            }
            filters
            if serviceReachable, let error = model.errorText, !model.rows.isEmpty {
                ResultLine(text: error, tone: .failure, kept: "The steps read before are kept.")
            }
            list
        }
        .pageColumn()
    }

    // MARK: Totals

    static func tile(_ total: ActivityTotalText) -> StatTileItem {
        StatTileItem(
            RunsRowMapper.agentName(total.agentId), value: total.value, detail: total.detail,
            symbol: "person.crop.circle")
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
                    options: [(Self.allId, "All projects")]
                        + projectChips.map { ($0, projectNames.shown($0)) },
                    selection: Binding(
                        get: { model.projectFilter ?? Self.allId },
                        set: { choose(project: $0) }))
            }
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
        var chips = Array(model.projectChoices.prefix(Self.projectChipCount))
        if let current = model.projectFilter, !chips.contains(current) { chips.append(current) }
        return chips
    }

    // MARK: List

    @ViewBuilder private var list: some View {
        if model.rows.isEmpty {
            if !model.hasLoaded {
                ContentShape(sentence: Self.loadingSentence) { Self.sampleRows.pageCard() }
            } else if let error = model.errorText, serviceReachable {
                ProblemStateView(
                    .failed, title: "The steps could not be read", message: error,
                    kept: "The runs and their steps are kept.", actionTitle: "Try again",
                    busy: model.isLoading
                ) { Task { await model.refresh() } }
                .fillsPage()
            } else if hasFilter {
                ProblemStateView.nothingFound(
                    message: Self.emptyFilteredMessage, actionTitle: "Show all agents and projects"
                ) {
                    Task {
                        await model.setAgent(nil)
                        await model.setProject(nil)
                    }
                }
                .fillsPage()
            } else {
                EmptyStateView(
                    symbol: Tokens.Icons.Thing.activity.symbol, title: Self.emptyTitle,
                    message: Self.emptyMessage, actionTitle: "New Run", action: newRun
                )
                .fillsPage()
            }
        } else {
            // Once for all rows: there can be thousands.
            let names = projectNames
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.rows) { row in
                    if row.id != model.rows.first?.id { ListRowLine() }
                    Button {
                        open(row)
                    } label: {
                        ActivityRowView(row: row, names: names)
                    }
                    .buttonStyle(ListRowStyle())
                    .contextMenu {
                        Button("Open Run") { openRun(row.runId) }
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

    /// The shape of the list while it loads; nobody sees its words.
    static var sampleRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<6, id: \.self) { index in
                if index > 0 { ListRowLine() }
                HStack(spacing: Tokens.Spacing.m) {
                    Text(verbatim: "00:00:00").avStyle("mono")
                    VStack(alignment: .leading, spacing: 0) {
                        Text(
                            verbatim: index.isMultiple(of: 2)
                                ? "What the agent did" : "A longer step of the run"
                        )
                        .avStyle("body")
                        Text(verbatim: "An agent, the run").avStyle("caption")
                    }
                }
                .foregroundStyle(Color.av.textSecondary)
                .listRow()
            }
        }
    }

    private var hasFilter: Bool { model.agentFilter != nil || model.projectFilter != nil }
}

/// The step whose detail is open, and the feed that holds it.
struct ActivityDetail {
    let feed: EventFeed
    var eventId: Int
}

/// A client that answers a feed's first load with the events from a little before one event,
/// so the detail finds an older step that the newest events would miss. Every later call goes
/// to `base` unchanged.
struct AroundEventClient: EventsClient {
    let base: any EventsClient
    let eventId: Int
    /// How many ids before the step the load starts, so a tool call's answer
    /// and the steps just before it are there too.
    static let before = 250

    /// The request the first load becomes; any other request is kept.
    static func request(_ request: EventsRequest, around eventId: Int) -> EventsRequest {
        guard request.tail != nil else { return request }
        return EventsRequest(
            runId: request.runId, afterId: max(0, eventId - before),
            limit: EventsRequest.maxLimit, kinds: request.kinds)
    }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        try await base.events(Self.request(request, around: eventId))
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        try await base.networkCoverage(runId: runId)
    }
}

/// One step of the Activity list: the content of a Timeline row (through
/// `EventRowMapper.content`), and under it the agent and the session. The time column also holds
/// the day of an older step.
struct ActivityRowView: View {
    let row: ActivityRow
    /// The projects of the page, to say which of them need their code.
    var names = ProjectNames([String]())

    /// The Timeline's content of the same step.
    var content: TimelineRowContent { EventRowMapper.content(row.step) }

    private var type: TimelineType {
        Tokens.timelineType(word: content.badgeType) ?? Tokens.timelineTypes[0]
    }

    private var agentName: String { RunsRowMapper.agentName(row.agentId) }

    /// The session's name: the run's own title, or the agent and project when it has none.
    var sessionName: String {
        guard let title = row.runTitle, !title.isEmpty else {
            return RunTitle.title(agent: agentName, project: names.shown(row.projectId))
        }
        return title
    }

    /// The second line: "Codex · Fix the login form". A session without a title names the agent
    /// itself.
    var place: String {
        guard let title = row.runTitle, !title.isEmpty else { return sessionName }
        return "\(agentName) \(RunNaming.separator) \(title)"
    }

    /// The widest time: a day before today. The font is monospaced, so any day and month of
    /// the same length is as wide.
    static let widestTime = "28 Dec 23:59:59"

    var body: some View {
        HStack(spacing: Tokens.Spacing.m) {
            // As wide as its widest form, so the rows line up.
            ZStack(alignment: .leading) {
                time(Self.widestTime).hidden()
                time(row.timeText)
            }
            // A badge has one width for every word.
            TypeBadge(type, word: content.badgeWord)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Tokens.Spacing.xs) {
                    if content.isError {
                        LineIcon("xmark").foregroundStyle(Color.av.degraded)
                    }
                    Text(verbatim: content.summary)
                        .avStyle("body")
                        .foregroundStyle(
                            content.isQuiet ? Color.av.textSecondary : Color.av.textPrimary)
                }
                Text(verbatim: place)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let duration = content.durationText {
                Text(verbatim: duration)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize()
            }
            if content.isRunning {
                ProgressView().controlSize(.mini)
            }
            if let symbol = content.trust.symbol {
                LineIcon(symbol)
                    .foregroundStyle(
                        content.trust.hasExclamation ? Color.av.relaxed : Color.av.textTertiary
                    )
                    .help(content.trust.spokenText ?? "")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(row.timeText), \(agentName), "
                + "\(content.badgeWord.lowercased()), \(content.summary). \(sessionName)"
                + (content.trust.spokenText.map { ". \($0)" } ?? "")
        )
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the details of this step.")
    }

    private func time(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("mono")
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
            .fixedSize()
    }
}
