import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The text of the empty and error states of the two event tabs.
enum EventTabText {
    static let waiting = "Waiting for the agent's first request…"
    static let nothingRecorded =
        "No events were recorded for this run. The agent's requests and tool calls show here."
    static let noMatch = "No events match the filter or the search."
    static let nothingInTime = "The run did nothing in the selected time. Show all of it again."
    static let sideCallsHidden = "Side calls are left out of this list."
    static let noRequests =
        "No network requests were recorded for this run. The agent's requests show here."
    static let noRequestsMatch = "No requests match the filter or the search."
    /// One line over a list that dropped its oldest rows to bound memory.
    static func dropped(_ count: Int, noun: String) -> String {
        "The oldest \(count) \(noun) are not shown."
    }
    static let loading = "Loading the record of this run…"
    static let neverStarted = "This run never started, so it has no record."
}

/// From the texts of Core to the types of the design system.
enum EventRowMapper {
    static func trust(_ mark: TrustMark) -> TrustGlyph {
        switch mark {
        case .host: .hostObserved
        case .guest: .guestReported
        case .guestRoot: .guestReportedWhileRoot
        case .agent: .agentReported
        case .agentSeenByHost: .agentSentHostSeen
        }
    }

    static func content(_ row: TimelineRowText) -> TimelineRowContent {
        TimelineRowContent(
            id: row.id, time: row.time, badgeType: row.badgeType, badgeWord: row.badgeWord,
            summary: row.summary, isError: row.isError, isRunning: row.isRunning,
            trust: trust(row.trust), isIndented: row.isIndented, isQuiet: row.isQuiet,
            durationText: row.durationText)
    }

    static func content(_ row: NetworkRowText) -> NetworkRowContent {
        NetworkRowContent(
            id: row.id, time: row.time, proto: row.proto, visibility: row.visibility,
            method: row.method, host: row.host, path: row.path, status: row.status,
            sent: row.sent, received: row.received, duration: row.duration, rule: row.rule,
            reason: row.reason, isBlocked: row.isBlocked, isMetadataOnly: row.isMetadataOnly,
            isError: row.isError)
    }
}

/// The search field of a tab.
struct EventSearchField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.av.textTertiary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityLabel(prompt)
        }
        .aviaryField()
    }
}

/// The Timeline tab of a run: the lanes over a live list of the run's
/// steps grouped by turn, one filter row, and the pill "N new events" while the list is scrolled
/// up. A click on a row opens its window.
struct RunTimelineTab: View {
    @State private var model: RunTimelineModel
    @State private var scrollRequest: ScrollRequest?
    /// The range, the mode and the window of the lanes, shared by the pages of the run.
    let trace: RunTraceModel
    /// The host names of the place picked on the map; their events are marked in the lanes.
    let highlightHosts: Set<String>
    let runActive: Bool
    /// True for a run that ended without ever starting.
    let neverStarted: Bool
    /// The events of the run, for the lanes.
    let events: [Event]
    let onOpen: (Int) -> Void

    init(
        model: RunTimelineModel, runActive: Bool, events: [Event] = [],
        trace: RunTraceModel = RunTraceModel(), highlightHosts: Set<String> = [],
        onOpen: @escaping (Int) -> Void = { _ in }, neverStarted: Bool = false
    ) {
        self.neverStarted = neverStarted
        self.trace = trace
        self.highlightHosts = highlightHosts
        self._model = State(initialValue: model)
        self.runActive = runActive
        self.events = events
        self.onOpen = onOpen
    }

    private var unread: Bool { model.errorText != nil && !model.hasLoaded }

    var body: some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                // Nothing was read: the list says so once, and there is nothing to draw above it.
                if !unread {
                    TimelineLanes(
                        model: model, trace: trace, events: events, highlightHosts: highlightHosts,
                        startsOpen: proxy.size.height >= RunTabMetrics.lanesFrom,
                        scrollRequest: $scrollRequest)
                    TimelineFilters(model: model)
                }
                TimelineList(
                    model: model, trace: trace, events: events, runActive: runActive,
                    neverStarted: neverStarted,
                    scrollRequest: scrollRequest, onOpen: onOpen)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        .onAppear { model.show() }
        .onDisappear { model.hide() }
        .onChange(of: runActive) { model.setRunActive(runActive) }
    }
}

/// The lanes of the Timeline. A view of its own: a letter typed in the search or a new row of the
/// list does not lay the lanes out again.
private struct TimelineLanes: View {
    let model: RunTimelineModel
    let trace: RunTraceModel
    let events: [Event]
    let highlightHosts: Set<String>
    let startsOpen: Bool
    @Binding var scrollRequest: ScrollRequest?
    /// What the person chose; nil leaves it to the height of the tab.
    @State private var chosenOpen: Bool?

    /// The lanes are always at the top, also for a run with no agent steps yet.
    var body: some View {
        let full = TraceLanes.layout(events: events, mode: trace.mode)
        // Zoom and pan only choose how much time the lanes show; the rows are not touched.
        let window = trace.window(layout: full, events: events)
        let layout = window.map { full.clipped(to: $0) } ?? full
        let open = chosenOpen ?? startsOpen
        TraceLanesHeader(
            layout: layout, figures: TraceLanes.figures(events: events, range: trace.timeRange),
            ticks: TraceLanes.ticks(layout: layout),
            highlights: layout.places(
                ofTimes: TraceLanes.hostEventTimes(events: events, hosts: highlightHosts)),
            mode: Binding(get: { trace.mode }, set: { trace.mode = $0 }), range: trace.timeRange,
            turns: TraceLanes.turns(events: events),
            onZoom: { trace.zoom(by: $0, layout: full, events: events) },
            onFit: { trace.fit() }, onLatest: { trace.latest() },
            onSelect: { eventId in
                let target = layout.marks.first { $0.id == eventId }?.rowId ?? eventId
                scroll(toEvent: target)
            },
            onDrag: { low, high in
                if high > low, let range = layout.timeRange(from: low, to: high) {
                    trace.select(range)
                }
            },
            onOpenPart: { low, high in
                guard let range = layout.timeRange(from: low, to: high) else { return false }
                return trace.zoom(to: range, layout: full, events: events)
            },
            onSelectTurn: { trace.select(TraceLanes.turnRange(events: events, turn: $0)) },
            onShowAll: { trace.clearRange() },
            advisorResults: AdvisorLane.results(events: events), isOpen: open,
            isKnown: model.hasLoaded,
            onToggle: { chosenOpen = !open })
    }

    /// Scrolls to the row of an event, or to the nearest row after it when filters hide it. The
    /// rows are newest first, so the nearest after is the smallest id from `id` on.
    private func scroll(toEvent id: Int) {
        let row =
            model.rows.filter { $0.id >= id }.min { $0.id < $1.id } ?? model.rows.first
        guard let row else { return }
        model.reveal(rowId: row.id)
        scrollRequest = ScrollRequest(
            id: TimelineItem.rowKey(row.id), serial: (scrollRequest?.serial ?? 0) + 1)
    }
}

/// The one filter row over the list: the search, the types and "Errors only".
struct TimelineFilters: View {
    @Bindable var model: RunTimelineModel

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            EventSearchField(prompt: "Search events…", text: $model.searchText)
                .frame(minWidth: 120)
            typesMenu
            Toggle("Errors only", isOn: $model.errorsOnly)
                .toggleStyle(.aviary)
                .fixedSize()
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .padding(.leading, Tokens.Spacing.xs)
        }
    }

    /// The types of rows. Agent and Network stand for several kinds each, and one of the two can
    /// be chosen; the kinds below them limit it further.
    private var typesMenu: some View {
        Menu {
            Button("All types") {
                model.selectedKinds = []
                model.scope = .all
            }
            Divider()
            scopeItem(.agent)
            scopeItem(.network)
            Divider()
            ForEach(RunTimelineModel.filterKinds, id: \.self) { kind in
                Toggle(
                    EventRows.badge(for: kind).word.capitalized,
                    isOn: Binding(
                        get: { model.selectedKinds.contains(kind) },
                        set: {
                            if $0 {
                                model.selectedKinds.insert(kind)
                            } else {
                                model.selectedKinds.remove(kind)
                            }
                        }))
            }
            Divider()
            Toggle("Side calls", isOn: $model.showSideCalls)
        } label: {
            Text(verbatim: Self.title(model)).aviaryMenuField()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Side calls are titles, summaries and checks the agent runs on the side")
        .accessibilityLabel("Filter by type")
        .accessibilityValue(Self.title(model))
    }

    private func scopeItem(_ scope: TimelineScope) -> some View {
        Toggle(
            scope.rawValue,
            isOn: Binding(
                get: { model.scope == scope }, set: { model.scope = $0 ? scope : .all }))
    }

    /// What the menu lets through: "All types", "Network", "Agent, 2 types", "All, side calls".
    static func title(_ model: RunTimelineModel) -> String {
        var parts: [String] = []
        if model.scope != .all { parts.append(model.scope.rawValue) }
        let kinds = model.selectedKinds.count
        if kinds > 0 { parts.append(kinds == 1 ? "1 type" : "\(kinds) types") }
        if model.showSideCalls {
            if parts.isEmpty { parts.append("All") }
            parts.append("side calls")
        }
        return parts.isEmpty ? "All types" : parts.joined(separator: ", ")
    }
}

/// The rows of the Timeline, or why there are none.
private struct TimelineList: View {
    let model: RunTimelineModel
    let trace: RunTraceModel
    let events: [Event]
    let runActive: Bool
    let neverStarted: Bool
    let scrollRequest: ScrollRequest?
    let onOpen: (Int) -> Void

    @ViewBuilder var body: some View {
        if let error = model.errorText, !model.hasLoaded {
            RecordFailure.page(error) { await model.refresh() }
        } else if !model.hasLoaded {
            LoadingStateView(sentence: EventTabText.loading, shape: .log(8))
        } else if model.rows.isEmpty {
            nothing
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                if model.errorText != nil {
                    TabNote(RecordFailure.older, symbol: Tokens.Icons.State.warning.symbol)
                }
                list
            }
        }
    }

    // Newest first: the list follows at the top, and the note of the dropped oldest
    // events stands at the bottom, the oldest end.
    private var list: some View {
        let repeated = TimeRail.repeatedTimes(
            model.shownItems.compactMap {
                if case .row(let row) = $0 { return (id: row.id, time: row.time) }
                return nil
            })
        return FollowingList(
            newestId: model.rows.first?.id, newCount: model.newEventCount,
            scrollRequest: scrollRequest, follows: trace.timeRange == nil,
            onFollowing: { model.setFollowing($0) },
            content: {
                ForEach(model.shownItems) { item in
                    switch item {
                    case .divider(let turn):
                        TurnDivider(turn: turn)
                    case .row(let row):
                        TimelineRow(
                            content: EventRowMapper.content(row),
                            showsTime: !repeated.contains(row.id),
                            onOpen: { onOpen(row.id) },
                            onSelectTurn: row.turn.map { turn in { selectTurn(turn) } })
                    }
                }
                if model.hasMoreTurns {
                    // The list is lazy, so this line is made only when the person scrolls
                    // to the end; then the turn before is added below.
                    OlderTurnLine()
                        .onAppear { model.showOlderTurn() }
                } else if model.droppedCount > 0 {
                    TabNote(EventTabText.dropped(model.droppedCount, noun: "events"))
                        .padding(.vertical, Tokens.Spacing.s)
                }
            })
    }

    /// Selects the time one turn took. The same call serves the menu of the lanes, so the range
    /// can be set without a drag.
    private func selectTurn(_ turn: Int) {
        trace.select(TraceLanes.turnRange(events: events, turn: turn))
    }

    private var hasOwnFilter: Bool {
        !model.selectedKinds.isEmpty || model.errorsOnly || model.scope != .all
            || !model.searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    @ViewBuilder private var nothing: some View {
        if model.totalCount > 0, hasOwnFilter {
            ProblemStateView.nothingFound(
                model.searchText, message: EventTabText.noMatch, actionTitle: "Clear the filters"
            ) {
                model.searchText = ""
                model.selectedKinds = []
                model.errorsOnly = false
                model.scope = .all
            }
            .fillsPage()
        } else if model.totalCount > 0, trace.timeRange != nil {
            ProblemStateView(
                .nothingFound, title: "Nothing in this time", message: EventTabText.nothingInTime,
                actionTitle: "Show all", action: { trace.clearRange() }
            )
            .fillsPage()
        } else if model.totalCount > 0, !model.showSideCalls {
            ProblemStateView(
                .nothingFound, title: "No events to show", message: EventTabText.sideCallsHidden,
                actionTitle: "Show side calls", action: { model.showSideCalls = true }
            )
            .fillsPage()
        } else {
            TabEmptyState(
                symbol: Tokens.Icons.Thing.timeline.symbol, title: emptyTitle, line: emptyText)
        }
    }

    private var emptyTitle: String {
        runActive ? "Nothing happened yet" : "Nothing was recorded"
    }

    private var emptyText: String {
        if neverStarted { return EventTabText.neverStarted }
        return runActive ? EventTabText.waiting : EventTabText.nothingRecorded
    }
}

/// The card of the lanes: one row with the figures and the zoom, then the lanes
/// Input, Model and Tools on one axis. Its menu holds the views Duration, Turns and Calls and
/// "Select turn", which selects a span of time as a drag across the lanes does; "Show all" clears
/// it. What a mark means is its help and is read by VoiceOver: the card has no key.
struct TraceLanesHeader: View {
    let layout: TraceLayout
    /// Duration, turns and calls: of the run, or of the selected span.
    let figures: TraceFigures
    let ticks: [TraceTick]
    /// Places to mark across the lanes, such as the connections of one host.
    let highlights: [Double]
    @Binding var mode: TraceViewMode
    /// The span the rows are limited to, or nil.
    let range: TraceTimeRange?
    let turns: [Int]
    /// A factor over 1 zooms in.
    let onZoom: (Double) -> Void
    let onFit: () -> Void
    let onLatest: () -> Void
    let onSelect: (Int) -> Void
    /// A drag across the lanes, as places on the axis, low to high.
    let onDrag: (Double, Double) -> Void
    /// Shows a part of the axis larger; false when the lanes cannot.
    let onOpenPart: (Double, Double) -> Bool
    let onSelectTurn: (Int) -> Void
    let onShowAll: () -> Void
    /// The result of each Advisor step, by event id; the lane shows only when it has marks.
    var advisorResults: [Int: AdviceResult] = [:]
    /// False shows only the figures and the button that opens the lanes.
    var isOpen = true
    /// False while the record was not read: the lanes are empty then, but nobody knows yet whether
    /// the agent did nothing.
    var isKnown = true
    var onToggle: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            head
            if isOpen {
                SwimlaneStrip(
                    items: Self.items(layout), duration: layout.total, onSelect: onSelect,
                    selection: range.flatMap { layout.places(of: $0) },
                    onDragSelect: { onDrag($0.lowerBound, $0.upperBound) },
                    axisLabels: ticks.map {
                        SwimlaneAxisLabel(fraction: $0.fraction, text: $0.label)
                    },
                    extraLanes: Self.extraLanes(layout, advisor: advisorResults),
                    turnLines: layout.turnLines.map { SwimlaneVLine(x: $0.x, label: $0.label) },
                    breaks: layout.breaks.map { SwimlaneVLine(x: $0.x, label: $0.label) },
                    highlights: highlights, framed: false,
                    onOpenCluster: { onOpenPart($0.lowerBound, $0.upperBound) }
                )
                .help("Drag across the lanes to show only that time.")
            }
            TraceRangeLine(range: range, onShowAll: onShowAll)
        }
        .padding(Tokens.Spacing.m)
        .background(Color.av.bgCard, in: card)
        .overlay(card.strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
    }

    private var card: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
    }

    /// The one row over the lanes: the figures at the left, what changes the lanes at the right.
    private var head: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.m) {
                HStack(spacing: Tokens.Spacing.m) { figureParts }
                    .modifier(SpokenFigures(figures: figures, isKnown: isKnown))
                Spacer(minLength: 0)
                controls
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                TabFlow(spacing: Tokens.Spacing.m, lineSpacing: Tokens.Spacing.xs) { figureParts }
                    .modifier(SpokenFigures(figures: figures, isKnown: isKnown))
                controls
            }
        }
    }

    @ViewBuilder private var figureParts: some View {
        figure(figures.durationTitle, isKnown ? figures.durationText : nil)
        figure("Turns", isKnown ? String(figures.turns) : nil)
        figure("Calls", isKnown ? String(figures.calls) : nil)
    }

    private struct SpokenFigures: ViewModifier {
        let figures: TraceFigures
        let isKnown: Bool

        func body(content: Content) -> some View {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    isKnown
                        ? "\(figures.durationTitle) \(figures.durationText), \(figures.turns) turns, "
                            + "\(figures.calls) calls"
                        : "The figures are being read")
        }
    }

    /// Which part of the run the lanes show, and how.
    private var controls: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if isOpen {
                options
                IconButton(symbol: "minus", label: "Zoom out") { onZoom(2) }
                IconButton(symbol: "plus", label: "Zoom in on the lanes") { onZoom(0.5) }
                Button("Fit", action: onFit)
                    .buttonStyle(.secondaryPill)
                    .help("Show the whole run")
                    .accessibilityHint("Shows the whole run")
            } else {
                IconButton(symbol: "chevron.down", label: "Show the lanes", action: onToggle)
            }
        }
        .fixedSize()
    }

    /// The choices a person makes now and then, in one menu.
    private var options: some View {
        Menu {
            Picker("Lane view", selection: $mode) {
                ForEach(TraceViewMode.allCases, id: \.self) { mode in
                    Text(verbatim: Self.modeText(mode)).tag(mode)
                }
            }
            .pickerStyle(.inline)
            if !turns.isEmpty {
                Menu("Select turn") {
                    ForEach(turns, id: \.self) { turn in
                        Button("Turn \(turn)") { onSelectTurn(turn) }
                    }
                }
            }
            Button("Follow the latest", action: onLatest)
            Divider()
            Button("Hide the lanes", action: onToggle)
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(RoundMenuStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("\(Self.modeText(mode)). Turns leaves out idle time.")
        .accessibilityLabel("Lane options")
        .accessibilityValue(Self.modeText(mode))
    }

    static func modeText(_ mode: TraceViewMode) -> String { "By \(mode.rawValue.lowercased())" }

    /// A figure with its word; nil while the record is read.
    private func figure(_ title: String, _ value: String?) -> some View {
        HStack(spacing: Tokens.Spacing.xs) {
            Text(title)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
            if let value {
                Text(verbatim: value)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
            } else {
                WordBone()
            }
        }
    }

    /// The Files and Memory lanes, always drawn. Each file operation has its own
    /// glyph.
    static func extraLanes(_ layout: TraceLayout, advisor: [Int: AdviceResult] = [:])
        -> [SwimlaneLaneSpec]
    {
        func lane(_ kind: TraceLaneKind, _ name: String, _ style: SwimlaneLaneSpec.Style)
            -> SwimlaneLaneSpec
        {
            let marks = layout.marks(in: kind)
            let items = marks.map {
                SwimlaneItem(
                    id: $0.id, type: SwimlaneItem.type(named: "TOOL"), start: $0.start, end: $0.end)
            }
            var styles: [Int: SwimlaneMarkStyle] = [:]
            for mark in marks {
                if let op = mark.op { styles[mark.id] = opStyle(op) }
            }
            return SwimlaneLaneSpec(name: name, style: style, items: items, markStyles: styles)
        }
        var lanes = [lane(.files, "Files", .files), lane(.memory, "Memory", .memory)]
        // The Advisor lane, only for a run with steps: a glyph per result.
        let steps = layout.marks(in: .advisor)
        if !steps.isEmpty {
            var styles: [Int: SwimlaneMarkStyle] = [:]
            for mark in steps {
                let result = advisor[mark.id] ?? .shown
                styles[mark.id] = SwimlaneMarkStyle(
                    symbol: AdvisorLane.symbol(result), name: AdvisorLane.word(result))
            }
            lanes.append(
                SwimlaneLaneSpec(
                    name: AdvisorLane.name, style: .memory,
                    items: steps.map {
                        SwimlaneItem(
                            id: $0.id, type: SwimlaneItem.type(named: "TOOL"), start: $0.start,
                            end: $0.end)
                    }, markStyles: styles))
        }
        // The Browser lane, only for a run with steps: one window per step.
        let browser = layout.marks(in: .browser)
        if !browser.isEmpty {
            var styles: [Int: SwimlaneMarkStyle] = [:]
            for mark in browser {
                styles[mark.id] = SwimlaneMarkStyle(
                    symbol: Tokens.Icons.Thing.browser.symbol, name: "Browser step")
            }
            lanes.append(
                SwimlaneLaneSpec(
                    name: TraceLaneKind.browser.rawValue, style: .memory,
                    items: browser.map {
                        SwimlaneItem(
                            id: $0.id, type: SwimlaneItem.type(named: "TOOL"), start: $0.start,
                            end: $0.end)
                    }, markStyles: styles))
        }
        return lanes
    }

    /// The glyph and the name of a file operation.
    static func opStyle(_ op: FileOp) -> SwimlaneMarkStyle {
        let symbol =
            switch op {
            case .read: "eye"
            case .create: "plus"
            case .write: "square.and.pencil"
            case .edit: "pencil"
            case .delete: "xmark"
            }
        return SwimlaneMarkStyle(symbol: symbol, name: opWord(op))
    }

    static func opWord(_ op: FileOp) -> String {
        switch op {
        case .read: "Read"
        case .create: "Create"
        case .write: "Write"
        case .edit: "Edit"
        case .delete: "Delete"
        }
    }

    /// The marks of the layout as items of the strip. The strip knows no unit: seconds, turns
    /// and calls all work.
    static func items(_ layout: TraceLayout) -> [SwimlaneItem] {
        layout.marks.filter { [.input, .model, .tools].contains($0.lane) }.map { mark in
            let word =
                switch mark.lane {
                case .input: "USER"
                case .model: "ASSISTANT"
                case .tools, .files, .memory, .advisor, .browser: "TOOL"
                }
            return SwimlaneItem(
                id: mark.id, type: SwimlaneItem.type(named: word), start: mark.start,
                end: mark.end, failed: mark.failed)
        }
    }
}
