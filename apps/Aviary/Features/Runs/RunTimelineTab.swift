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
            trust: trust(row.trust),
            details: row.details.map { KeyValueRow(key: $0.key, value: $0.value, monospaced: true) }
        )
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

/// The Timeline tab of a run (spec 5.5): a live list of the run's events, with a filter row, a
/// row that expands in place, and the pill "N new events" while the list is scrolled up. The
/// swimlane card and nesting come in a later version.
struct RunTimelineTab: View {
    @State private var model: RunTimelineModel
    @State private var expanded: Int?
    let runActive: Bool

    init(model: RunTimelineModel, runActive: Bool) {
        self._model = State(initialValue: model)
        self.runActive = runActive
    }

    init(run: RunSummary, client: any EventsClient) {
        let active = Formatting.isActive(run.state)
        self.init(
            model: RunTimelineModel(client: client, runId: run.id, runActive: active),
            runActive: active)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            filterRow
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.show() }
        .onDisappear { model.hide() }
        .onChange(of: runActive) { model.setRunActive(runActive) }
    }

    private var filterRow: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            EventSearchField(prompt: "Search events…", text: $model.searchText)
            HStack(spacing: Tokens.Spacing.m) {
                kindMenu
                Toggle("Errors only", isOn: $model.errorsOnly)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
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
                onFollowing: { model.setFollowing($0) },
                content: {
                    ForEach(model.rows) { row in
                        TimelineRow(
                            content: EventRowMapper.content(row), isExpanded: expanded == row.id,
                            onToggle: { expanded = expanded == row.id ? nil : row.id },
                            onCopy: { RunsFolder.copy($0) })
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
