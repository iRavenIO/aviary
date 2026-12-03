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
            trust: trust(row.trust), isIndented: row.isIndented, isQuiet: row.isQuiet)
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
    @State private var mode: TraceViewMode = .duration
    let runActive: Bool
    /// The events of the run, for the lanes.
    let events: [Event]
    let onOpen: (Int) -> Void

    init(
        model: RunTimelineModel, runActive: Bool, events: [Event] = [],
        onOpen: @escaping (Int) -> Void = { _ in }
    ) {
        self._model = State(initialValue: model)
        self.runActive = runActive
        self.events = events
        self.onOpen = onOpen
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            filterRow
            lanes
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.show() }
        .onDisappear { model.hide() }
        .onChange(of: runActive) { model.setRunActive(runActive) }
    }

    // MARK: Lanes

    @ViewBuilder private var lanes: some View {
        let layout = TraceLanes.layout(events: events, mode: mode)
        if !layout.marks.isEmpty {
            TraceLanesHeader(
                layout: layout, mode: $mode,
                onSelect: { eventId in
                    let target = layout.marks.first { $0.id == eventId }?.rowId ?? eventId
                    scroll(toEvent: target)
                })
        }
    }

    /// Scrolls to the row of an event, or to the nearest row after it when filters hide it.
    private func scroll(toEvent id: Int) {
        let row = model.rows.first { $0.id >= id } ?? model.rows.last
        guard let row else { return }
        scrollRequest = ScrollRequest(
            id: TimelineItem.rowKey(row.id), serial: (scrollRequest?.serial ?? 0) + 1)
    }

    // MARK: Filters

    private var filterRow: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            EventSearchField(prompt: "Search events…", text: $model.searchText)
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
            if model.droppedCount > 0 {
                Text(EventTabText.dropped(model.droppedCount, noun: "events"))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
            FollowingList(
                lastId: model.rows.last?.id, newCount: model.newEventCount,
                scrollRequest: scrollRequest,
                onFollowing: { model.setFollowing($0) },
                content: {
                    ForEach(model.items) { item in
                        switch item {
                        case .divider(let turn):
                            TurnDivider(turn: turn)
                        case .row(let row):
                            TimelineRow(
                                content: EventRowMapper.content(row), onOpen: { onOpen(row.id) })
                        }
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

/// The header of the Timeline (ruling E29): the lanes Input, Model and Tools, and the switch
/// between the views Duration, Turns and Calls.
struct TraceLanesHeader: View {
    let layout: TraceLayout
    @Binding var mode: TraceViewMode
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack {
                Spacer(minLength: 0)
                Picker("View", selection: $mode) {
                    ForEach(TraceViewMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                .accessibilityLabel("Lane view: duration, turns or calls")
            }
            SwimlaneStrip(items: Self.items(layout), duration: layout.total, onSelect: onSelect)
        }
    }

    /// The marks of the layout as items of the strip. The strip knows no unit: seconds, turns
    /// and calls all work.
    static func items(_ layout: TraceLayout) -> [SwimlaneItem] {
        layout.marks.map { mark in
            let word =
                switch mark.lane {
                case .input: "USER"
                case .model: "ASSISTANT"
                case .tools: "TOOL"
                }
            return SwimlaneItem(
                id: mark.id, type: SwimlaneItem.type(named: word), start: mark.start,
                end: mark.end, failed: mark.failed)
        }
    }
}
