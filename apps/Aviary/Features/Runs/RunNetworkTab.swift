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
    /// The run's settings, for the Block list editor; nil shows no editor.
    let blockList: RunSettingsModel?
    @State private var blockListOpen: Bool

    init(
        model: RunNetworkModel, runActive: Bool, selection: Int? = nil, trace: RunTraceModel? = nil,
        hoveredRow: Int? = nil, blockList: RunSettingsModel? = nil, blockListOpen: Bool = false,
        onOpen: @escaping (Int) -> Void = { _ in }
    ) {
        self.trace = trace
        self.blockList = blockList
        self._blockListOpen = State(initialValue: blockListOpen)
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
            if let blockList { blockListSection(blockList) }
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
        .onAppear {
            model.show()
            if let blockList, !blockList.isLoaded { Task { await blockList.load() } }
        }
        .onDisappear { model.hide() }
        .onChange(of: runActive) { model.setRunActive(runActive) }
        .onChange(of: selection) {
            if let id = selection {
                onOpen(id)
                selection = nil
            }
        }
    }

    /// The block list beside the requests (next version plan, D3): the project's
    /// `run.network.deny`, in both network modes. It is saved with `setProjectSetting` and
    /// read at the next start, as the text under it says.
    private func blockListSection(_ settings: RunSettingsModel) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: "\(BlockListText.title) (\(settings.blockListCount))")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                Text(verbatim: settings.blockListNote)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: Tokens.Spacing.s)
                Button(blockListOpen ? "Hide" : "Edit") { blockListOpen.toggle() }
                    .buttonStyle(.chip)
                    .accessibilityLabel(
                        blockListOpen ? "Hide the block list" : "Edit the block list")
            }
            if blockListOpen {
                RunSettingListEditor(
                    model: settings, key: .networkDeny, title: BlockListText.title, kind: .hosts,
                    entries: settings.entries(.networkDeny), countries: [],
                    emptyText: BlockListText.empty)
                Text(verbatim: BlockListText.nextRun)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                if let error = settings.rowErrors[.networkDeny] {
                    Text(verbatim: error)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.errorWord)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Tokens.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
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
