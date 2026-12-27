import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Network tab of a run: the map, the coverage strip, which holds the filters, the
/// search, and a live table of the run's requests. The map folds where fewer than five rows would
/// have room under it. No Process column, no Allow button and no bodies in this version. Host, path and reason are shown as plain text only.
struct RunNetworkTab: View {
    @State private var model: RunNetworkModel
    let runActive: Bool
    /// True for a run that ended without ever starting.
    let neverStarted: Bool
    /// A click on a row opens its window.
    let onOpen: (Int) -> Void
    /// The range shared by the page, shown here too; "Show all" clears it for every tab.
    let trace: RunTraceModel?
    /// The run's settings, for the Block list editor; nil shows no editor.
    let blockList: RunSettingsModel?
    @Environment(\.closedKeys) private var closed
    @State private var blockListOpen: Bool
    /// What the person chose; nil leaves it to the height of the tab.
    @State private var mapChosen: Bool?
    /// The height the open editor of the block list needs; nil before it was drawn.
    @State private var editorHeight: Double?

    init(
        model: RunNetworkModel, runActive: Bool, trace: RunTraceModel? = nil,
        hoveredRow: Int? = nil, blockList: RunSettingsModel? = nil, blockListOpen: Bool = false,
        onOpen: @escaping (Int) -> Void = { _ in }, neverStarted: Bool = false
    ) {
        self.neverStarted = neverStarted
        self.trace = trace
        self.blockList = blockList
        self._blockListOpen = State(initialValue: blockListOpen)
        // The row under the pointer is the model's: the map then shows only its places.
        if let hoveredRow { model.hoveredRow = hoveredRow }
        self._model = State(initialValue: model)
        self.runActive = runActive
        self.onOpen = onOpen
    }

    var body: some View {
        GeometryReader { proxy in
            let mapFrom =
                RunTabMetrics.mapFrom + (blockList == nil ? 0 : RunTabMetrics.blockListRoom)
            let mapShown = mapChosen ?? (proxy.size.height >= mapFrom && !blockListOpen)
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                TraceRangeLine(range: trace?.timeRange, onShowAll: { trace?.clearRange() })
                if let blockList {
                    blockListSection(blockList, room: proxy.size.height)
                        .padding(.bottom, Tokens.Spacing.s)
                }
                if model.hasMap, mapShown {
                    NetworkMapSection(model: model, live: runActive)
                        .padding(.bottom, Tokens.Spacing.l)
                }
                CoverageStrip(
                    counts: counts, selected: Self.stripSelection(model.filter),
                    onSelect: { model.filter = Self.filter(for: $0, current: model.filter) })
                HStack(spacing: Tokens.Spacing.s) {
                    EventSearchField(prompt: "Search requests…", text: $model.searchText)
                    if model.hasMap {
                        Button(mapShown ? "Hide the map" : "Show the map") {
                            mapChosen = !mapShown
                        }
                        .buttonStyle(.secondaryPill)
                        .fixedSize()
                    }
                }
                content(width: proxy.size.width)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        .onAppear {
            model.show()
            if let blockList, !blockList.isLoaded { Task { await blockList.load() } }
        }
        .onDisappear { model.hide() }
        .onChange(of: runActive) { model.setRunActive(runActive) }
    }

    /// The block list beside the requests: the project's
    /// `run.network.deny`, in both network modes. It is saved with `setProjectSetting` and
    /// read at the next start, as the text under it says.
    private func blockListSection(_ settings: RunSettingsModel, room: Double) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(verbatim: "\(BlockListText.title) (\(settings.blockListCount))")
                        .avStyle("cardTitle")
                        .foregroundStyle(Color.av.textPrimary)
                    TabNote(settings.blockListNote)
                }
                Spacer(minLength: 0)
                if closed[.networkDeny] == nil {
                    Button(blockListOpen ? "Close" : "Edit") { blockListOpen.toggle() }
                        .buttonStyle(.secondaryPill)
                        .fixedSize()
                        .accessibilityLabel(
                            blockListOpen ? "Close the block list" : "Edit the block list")
                }
            }
            if let lock = closed[.networkDeny] {
                ClosedValue(lock.value, note: lock.by)
            } else if blockListOpen {
                // A long list scrolls inside its card and leaves the requests their room.
                AvScroll { editor(settings) }
                    .frame(maxHeight: editorHeight.map { min($0, room * 0.4) })
            }
        }
        .pageCard()
    }

    private func editor(_ settings: RunSettingsModel) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            RunSettingListEditor(
                model: settings, key: .networkDeny, title: BlockListText.title, kind: .hosts,
                entries: settings.entries(.networkDeny), countries: [],
                emptyText: BlockListText.empty)
            TabNote(BlockListText.nextRun)
            if let error = settings.rowErrors[.networkDeny] {
                ResultLine(text: error, tone: .failure)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Double.self, of: { $0.size.height }, action: { editorHeight = $0 })
    }

    private var counts: CoverageCounts {
        let c = model.coverage
        return CoverageCounts(
            connections: c.connections, inspected: c.inspected, metadataOnly: c.metadataOnly,
            blocked: c.blocked, droppedIPv6Packets: c.droppedIPv6Packets)
    }

    /// The strip is the one place of the filters, so the number of the filter that holds is
    /// always marked.
    static func stripSelection(_ filter: NetworkFilter) -> CoverageFilter {
        switch filter {
        case .all: .connections
        case .inspected: .inspected
        case .metadataOnly: .metadataOnly
        case .blocked: .blocked
        }
    }

    /// A number of the strip sets the matching filter. "connections" shows all rows; the dropped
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

    @ViewBuilder private func content(width: Double) -> some View {
        if let error = model.errorText, !model.hasLoaded {
            RecordFailure.page(error) { await model.refresh() }
        } else if !model.hasLoaded {
            LoadingStateView(sentence: EventTabText.loading, shape: .log(8))
        } else if model.rows.isEmpty {
            nothing
        } else {
            if model.errorText != nil {
                TabNote(RecordFailure.older, symbol: Tokens.Icons.State.warning.symbol)
            }
            RunRequestTable(model: model, width: width, onOpen: onOpen)
        }
    }

    private var hasOwnFilter: Bool {
        model.filter != .all || model.placeFilter != nil
            || !model.searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    @ViewBuilder private var nothing: some View {
        if model.totalCount > 0, hasOwnFilter {
            ProblemStateView.nothingFound(
                model.searchText, message: EventTabText.noRequestsMatch,
                actionTitle: "Clear the filters"
            ) {
                model.searchText = ""
                model.filter = .all
                model.placeFilter = nil
            }
            .fillsPage()
        } else if model.totalCount > 0, let trace, trace.timeRange != nil {
            ProblemStateView(
                .nothingFound, title: "Nothing in this time",
                message: "The run made no request in the selected time.",
                actionTitle: "Show all", action: { trace.clearRange() }
            )
            .fillsPage()
        } else {
            TabEmptyState(
                symbol: Tokens.Icons.Thing.network.symbol, title: "No requests", line: emptyText)
        }
    }

    private var emptyText: String {
        if neverStarted { return EventTabText.neverStarted }
        return runActive ? EventTabText.waiting : EventTabText.noRequests
    }
}
