import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Network tab of a run (spec 5.8): the coverage strip, the filter chips and search, and a
/// live table of the run's requests. No Process column, no Allow button and no bodies in this
/// version. Host, path and reason are shown as plain text only.
struct RunNetworkTab: View {
    @State private var model: RunNetworkModel
    @State private var selection: Int?
    let runActive: Bool
    /// A click on a row opens its window (ruling E28).
    let onOpen: (Int) -> Void
    /// The range shared by the page, shown here too; "Show all" clears it for every tab.
    let trace: RunTraceModel?

    init(
        model: RunNetworkModel, runActive: Bool, selection: Int? = nil, trace: RunTraceModel? = nil,
        hoveredRow: Int? = nil, onOpen: @escaping (Int) -> Void = { _ in }
    ) {
        self.trace = trace
        // The row under the pointer is the model's: the map then shows only its places.
        if let hoveredRow { model.hoveredRow = hoveredRow }
        self._model = State(initialValue: model)
        self._selection = State(initialValue: selection)
        self.runActive = runActive
        self.onOpen = onOpen
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            TraceRangeLine(range: trace?.timeRange, onShowAll: { trace?.clearRange() })
            if model.hasMap {
                NetworkMapSection(model: model, live: runActive)
            }
            AvScroll(.horizontal, showsIndicators: false) {
                CoverageStrip(
                    counts: counts, selected: stripSelection,
                    onSelect: { model.filter = Self.filter(for: $0, current: model.filter) })
            }
            FilterChips(
                options: NetworkFilter.allCases.map { (id: $0, title: $0.rawValue) },
                selection: $model.filter)
            EventSearchField(prompt: "Search requests…", text: $model.searchText)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.show() }
        .onDisappear { model.hide() }
        .onChange(of: runActive) { model.setRunActive(runActive) }
        .onChange(of: selection) {
            if let id = selection {
                onOpen(id)
                selection = nil
            }
        }
    }

    private var counts: CoverageCounts {
        let c = model.coverage
        return CoverageCounts(
            connections: c.connections, inspected: c.inspected, metadataOnly: c.metadataOnly,
            blocked: c.blocked, droppedIPv6Packets: c.droppedIPv6Packets)
    }

    private var stripSelection: CoverageFilter? {
        switch model.filter {
        case .all: nil
        case .inspected: .inspected
        case .metadataOnly: .metadataOnly
        case .blocked: .blocked
        }
    }

    /// A number of the strip sets the matching chip. "connections" shows all rows; the dropped
    /// IPv6 packets have no row (they are counted, not listed), so that number changes nothing.
    static func filter(for strip: CoverageFilter, current: NetworkFilter) -> NetworkFilter {
        switch strip {
        case .connections: .all
        case .inspected: .inspected
        case .metadataOnly: .metadataOnly
        case .blocked: .blocked
        case .dropped: current
        }
    }

    @ViewBuilder private var content: some View {
        if let error = model.errorText, !model.hasLoaded {
            message(error)
        } else if !model.hasLoaded {
            message(EventTabText.loading)
        } else if model.rows.isEmpty {
            message(emptyText)
        } else {
            NetworkTable(
                rows: model.shownRows.map(EventRowMapper.content), selection: $selection,
                newCount: model.newEventCount, hovered: model.hoveredRow,
                onFollowing: { model.setFollowing($0) }, onHover: { model.hoveredRow = $0 },
                turnDividers: model.turnDividers, hasMore: model.hasMoreTurns,
                onReachEnd: { model.showOlderTurn() })
            // The oldest rows are at the bottom (ruling L13), so the note stands there.
            if !model.hasMoreTurns, model.droppedCount > 0 {
                Text(EventTabText.dropped(model.droppedCount, noun: "requests"))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
        }
    }

    private var emptyText: String {
        if model.totalCount > 0 { return EventTabText.noRequestsMatch }
        return runActive ? EventTabText.waiting : EventTabText.noRequests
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
