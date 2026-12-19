import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The text of the empty and error states of the two event tabs.
enum EventTabText {
    static let waiting = "Waiting for the agent's first request..."
    static let nothingRecorded = "No events were recorded for this run."
    static let noMatch = "No events match the filter or the search."
    static let noRequests = "No network requests were recorded for this run."
    static let noRequestsMatch = "No requests match the filter or the search."
    /// One line over a list that dropped its oldest rows to bound memory.
    static func dropped(_ count: Int, noun: String) -> String {
        "The oldest \(count) \(noun) are not shown."
    }
    static let loading = "Loading the record of this run..."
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

/// A search field in the style of the Runs page, for the tabs.
struct EventSearchField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.av.textTertiary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: 28)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
        .accessibilityLabel(prompt)
    }
}

/// The Timeline tab of a run (spec 5.5, ruling E29): the lanes over a live list of the run's
/// steps grouped by turn, a filter row, and the pill "N new events" while the list is scrolled
/// up. A click on a row opens its window.
struct RunTimelineTab: View {
    @State private var model: RunTimelineModel
    @State private var scrollRequest: ScrollRequest?
    /// The range, the mode and the window of the lanes, shared by the pages of the run.
    let trace: RunTraceModel
    /// The host names of the place picked on the map; their events are marked in the lanes.
    let highlightHosts: Set<String>
    let runActive: Bool
    /// The events of the run, for the lanes.
    let events: [Event]
    let onOpen: (Int) -> Void

    init(
        model: RunTimelineModel, runActive: Bool, events: [Event] = [],
        trace: RunTraceModel = RunTraceModel(), highlightHosts: Set<String> = [],
        onOpen: @escaping (Int) -> Void = { _ in }
    ) {
        self.trace = trace
        self.highlightHosts = highlightHosts
        self._model = State(initialValue: model)
        self.runActive = runActive
        self.events = events
        self.onOpen = onOpen
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            lanes
            filterRow
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.show() }
        .onDisappear { model.hide() }
        .onChange(of: runActive) { model.setRunActive(runActive) }
    }

    // MARK: Lanes

    /// The lanes are always at the top, also for a run with no agent steps yet.
    @ViewBuilder private var lanes: some View {
        let full = TraceLanes.layout(events: events, mode: trace.mode)
        // Zoom and pan only choose how much time the lanes show; the rows are not touched.
        let window = trace.window(layout: full, events: events)
        let layout = window.map { full.clipped(to: $0) } ?? full
        TraceLanesHeader(
            layout: layout, figures: TraceLanes.figures(events: events, range: trace.timeRange),
            ticks: TraceLanes.ticks(layout: layout),
            highlights: layout.places(
                ofTimes: TraceLanes.hostEventTimes(events: events, hosts: highlightHosts)),
            mode: Binding(get: { trace.mode }, set: { trace.mode = $0 }), range: trace.timeRange,
            turns: TraceLanes.turns(events: events), following: trace.isFollowing,
            zoomedIn: window != nil,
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
            onSelectTurn: { selectTurn($0) }, onShowAll: { trace.clearRange() },
            advisorResults: AdvisorLane.results(events: events))
    }

    /// Selects the time one turn took. The same call serves the menu and the row's action, so the
    /// range can be set without a drag.
    private func selectTurn(_ turn: Int) {
        trace.select(TraceLanes.turnRange(events: events, turn: turn))
    }

    /// Scrolls to the row of an event, or to the nearest row after it when filters hide it. The
    /// rows are newest first (ruling L13), so the nearest after is the smallest id from `id` on.
    private func scroll(toEvent id: Int) {
        let row =
            model.rows.filter { $0.id >= id }.min { $0.id < $1.id } ?? model.rows.first
        guard let row else { return }
        model.reveal(rowId: row.id)
        scrollRequest = ScrollRequest(
            id: TimelineItem.rowKey(row.id), serial: (scrollRequest?.serial ?? 0) + 1)
    }

    // MARK: Filters

    private var filterRow: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            EventSearchField(prompt: "Search events…", text: $model.searchText)
            // Finding F6: in a narrow window the filters scroll sideways instead of widening
            // the page.
            AvScroll(.horizontal, showsIndicators: false) { filters }
        }
    }

    private var filters: some View {
        HStack(spacing: Tokens.Spacing.m) {
            Picker("Show", selection: $model.scope) {
                ForEach(TimelineScope.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .accessibilityLabel("Show agent steps, network, or all")
            kindMenu
            Toggle("Errors only", isOn: $model.errorsOnly)
                .toggleStyle(.checkbox)
                .controlSize(.small)
            Toggle("Side calls", isOn: $model.showSideCalls)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help("Titles, summaries and checks the agent runs on the side")
            Spacer(minLength: 0)
        }
    }

    private var kindMenu: some View {
        Menu {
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
            Button("All types") { model.selectedKinds = [] }
        } label: {
            Text(
                model.selectedKinds.isEmpty
                    ? "All types"
                    : "\(model.selectedKinds.count) of \(RunTimelineModel.filterKinds.count) types")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .controlSize(.small)
        .accessibilityLabel("Filter by type")
    }

    // MARK: Rows

    @ViewBuilder private var content: some View {
        if let error = model.errorText, !model.hasLoaded {
            message(error)
        } else if !model.hasLoaded {
            message(EventTabText.loading)
        } else if model.rows.isEmpty {
            message(emptyText)
        } else {
            // Newest first (ruling L13): the list follows at the top, and the note of the
            // dropped oldest events stands at the bottom, the oldest end.
            let repeated = TimeRail.repeatedTimes(
                model.shownItems.compactMap {
                    if case .row(let row) = $0 { return (id: row.id, time: row.time) }
                    return nil
                })
            FollowingList(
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
                        Text(EventTabText.dropped(model.droppedCount, noun: "events"))
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textTertiary)
                            .padding(.vertical, Tokens.Spacing.s)
                    }
                })
        }
    }

    private var emptyText: String {
        if model.totalCount > 0 { return EventTabText.noMatch }
        return runActive ? EventTabText.waiting : EventTabText.nothingRecorded
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(text)
    }
}

/// The header of the Timeline (ruling E29): the lanes Input, Model and Tools on one axis, the
/// switch between the views Duration, Turns and Calls, and the selection of a span of time. A
/// drag across the lanes selects; the menu "Select turn" does the same without a drag; "Show all"
/// clears it.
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
    /// The window follows the present.
    let following: Bool
    /// The lanes show less than the whole run.
    let zoomedIn: Bool
    /// A factor over 1 zooms in.
    let onZoom: (Double) -> Void
    let onFit: () -> Void
    let onLatest: () -> Void
    let onSelect: (Int) -> Void
    /// A drag across the lanes, as places on the axis, low to high.
    let onDrag: (Double, Double) -> Void
    let onSelectTurn: (Int) -> Void
    let onShowAll: () -> Void
    /// The result of each Advisor step, by event id; the lane shows only when it has marks.
    var advisorResults: [Int: AdviceResult] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.xl) {
                figure("Duration", figures.durationText)
                figure("Turns", String(figures.turns))
                figure("Calls", String(figures.calls))
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "Duration \(figures.durationText), \(figures.turns) turns, \(figures.calls) calls")
            HStack(spacing: Tokens.Spacing.s) {
                if !turns.isEmpty {
                    Menu {
                        ForEach(turns, id: \.self) { turn in
                            Button("Turn \(turn)") { onSelectTurn(turn) }
                        }
                    } label: {
                        Text("Select turn")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .controlSize(.small)
                    .accessibilityLabel("Select a turn to show")
                }
                Spacer(minLength: 0)
                Picker("View", selection: $mode) {
                    ForEach(TraceViewMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                .accessibilityLabel(
                    "Lane view. Turns leaves out idle time; Duration shows the whole time axis")
                Button {
                    onZoom(0.5)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .help("Zoom in on the lanes")
                .accessibilityLabel("Zoom in")
                Button {
                    onZoom(2)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .help("Zoom out")
                .accessibilityLabel("Zoom out")
                Button("Fit", action: onFit)
                    .help("Show the whole run")
                if !following {
                    Button("Latest", action: onLatest)
                        .help("Follow the newest events again")
                }
            }
            .controlSize(.small)
            SwimlaneStrip(
                items: Self.items(layout), duration: layout.total, onSelect: onSelect,
                selection: range.flatMap { layout.places(of: $0) },
                onDragSelect: { onDrag($0.lowerBound, $0.upperBound) },
                axisLabels: ticks.map { SwimlaneAxisLabel(fraction: $0.fraction, text: $0.label) },
                extraLanes: Self.extraLanes(layout, advisor: advisorResults),
                turnLines: layout.turnLines.map { SwimlaneVLine(x: $0.x, label: $0.label) },
                breaks: layout.breaks.map { SwimlaneVLine(x: $0.x, label: $0.label) },
                highlights: highlights)
            legend
            if layout.marks.isEmpty {
                Text("No agent steps yet. The lanes fill in as the agent works.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            } else if range == nil {
                Text("Drag across the lanes to show only that time.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
            if let range {
                HStack(spacing: Tokens.Spacing.s) {
                    Text(verbatim: "Showing \(range.text())")
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .accessibilityLabel("Showing only \(range.text())")
                    Button("Show all", action: onShowAll)
                        .controlSize(.small)
                }
            }
        }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
            Text(verbatim: value)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
        }
    }

    /// The Files and Memory lanes, always drawn (ruling E65). Each file operation has its own
    /// glyph and colour.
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
        // The Advisor lane, only for a run with steps: a glyph per result, in its own colour.
        let steps = layout.marks(in: .advisor)
        if !steps.isEmpty {
            var styles: [Int: SwimlaneMarkStyle] = [:]
            for mark in steps {
                let result = advisor[mark.id] ?? .shown
                styles[mark.id] = SwimlaneMarkStyle(
                    symbol: AdvisorLane.symbol(result), color: Color.av.laneAdvisor)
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
        return lanes
    }

    /// The glyph and colour token of a file operation.
    static func opStyle(_ op: FileOp) -> SwimlaneMarkStyle {
        switch op {
        case .read: SwimlaneMarkStyle(symbol: "eye", color: Color.av.textSecondary)
        case .create: SwimlaneMarkStyle(symbol: "plus", color: Color.av.stateCompleted)
        case .write: SwimlaneMarkStyle(symbol: "square.and.pencil", color: Color.av.accent)
        case .edit: SwimlaneMarkStyle(symbol: "pencil", color: Color.av.agentDroid)
        case .delete: SwimlaneMarkStyle(symbol: "xmark", color: Color.av.stateFailed)
        }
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

    /// A small key under the lanes: one glyph and word per operation.
    private var legend: some View {
        HStack(spacing: Tokens.Spacing.m) {
            ForEach(FileOp.allCases, id: \.self) { op in
                let style = Self.opStyle(op)
                HStack(spacing: Tokens.Spacing.xs) {
                    Image(systemName: style.symbol)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(style.color)
                    Text(Self.opWord(op))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                }
            }
            if !Self.hasFileActivity(layout) {
                Text("No file activity")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
            ForEach(advisorKey, id: \.self) { result in
                HStack(spacing: Tokens.Spacing.xs) {
                    Image(systemName: AdvisorLane.symbol(result))
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.av.laneAdvisor)
                    Text(AdvisorLane.word(result))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            advisorKey.isEmpty
                ? "Key: read, create, write, edit, delete"
                : "Key: read, create, write, edit, delete. "
                    + AdvisorLane.label(advisorKey))
    }

    /// The results the Advisor lane shows now, in a fixed order.
    private var advisorKey: [AdviceResult] {
        let shown = Set(layout.marks(in: .advisor).compactMap { advisorResults[$0.id] })
        return AdviceResult.allCases.filter(shown.contains)
    }

    static func hasFileActivity(_ layout: TraceLayout) -> Bool {
        TraceLaneKind.allCases.filter(\.alwaysShown).contains { !layout.marks(in: $0).isEmpty }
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
