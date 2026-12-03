import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The tabs of the trace. Changes holds what the Review page holds for this run (ruling E38).
enum TraceTab: String, CaseIterable, Hashable {
    /// The run's terminal: first, and the tab a run opens in (ruling E75).
    case terminal = "Terminal"
    case timeline = "Timeline"
    case network = "Network"
    case changes = "Changes"
    /// The writes to the agent's memory, from its own tool calls.
    case memory = "Memory"
}

/// The middle and right columns of trace mode (ruling E14): the trace with its switch, and the
/// session panel. The Timeline, the Network tab and the panel read one shared `EventFeed`; the
/// panel is a pure function of its events (`SessionUse`). The panel goes to the window's right
/// panel (finding F4) when the shell gives one.
struct RunTracePage: View {
    let run: RunSummary
    let now: Date
    /// Draws the session panel in a column of the page itself. The app passes false and the
    /// panel shows in the window's right panel; the render tests pass true, as no window is there.
    let showsPanel: Bool
    let loader: (any EventBlobLoading)?
    @Binding var tab: TraceTab
    /// Files of this run that wait for a decision, for the label of the Changes tab.
    let changesToReview: Int
    @State private var changesTab: RunChangesTabModel?
    /// The range, the mode and the window of the lanes: one for all the pages of the run.
    @State private var traceModel: RunTraceModel
    @State private var memoryTab: MemoryTabModel?
    @State private var timeline: RunTimelineModel?
    @State private var network: RunNetworkModel?
    /// The one feed of the open run: every kind, shared by the three readers.
    @State private var feed: EventFeed?
    @State private var detailId: Int?
    /// The permissions of the run, read from the daemon; nil with no daemon.
    @State private var settings: SessionSettingsModel?
    private let initialDetailStates: [BlobSlot: BlobState]
    /// The daemon's file history, for the History controls of Changes and Memory.
    private let history: (any FileHistoryClient)?
    /// The daemon's terminal calls, for the Terminal tab; nil with no daemon.
    private let terminalClient: (any TerminalClient)?
    /// For tests: a fixed text in place of the live terminal.
    private let terminalPreview: String?
    /// Resumes the ended run from the Terminal tab's Play (ruling E81); nil when it cannot.
    private let onResume: (() -> Void)?
    /// The window's right panel; nil outside the main window.
    @Environment(RightPanelSlot.self) private var rightPanel: RightPanelSlot?
    /// Marks this page's content in the right panel.
    @State private var panelOwner = UUID()

    init(
        run: RunSummary, client: (any EventsClient)?, now: Date, showsPanel: Bool,
        tab: Binding<TraceTab>, changesToReview: Int = 0, changesClient: (any ChangesClient)? = nil,
        onChangesDecision: (@MainActor () -> Void)? = nil,
        loader: (any EventBlobLoading)? = nil, policyClient: (any RunPolicyClient)? = nil,
        onResume: (() -> Void)? = nil
    ) {
        let active = Formatting.isActive(run.state)
        let feed = client.map { EventFeed(client: $0, runId: run.id) }
        let timeline = feed.map { RunTimelineModel(sharing: $0, runActive: active) }
        let network = client.flatMap { client in
            feed.map {
                RunNetworkModel(
                    client: client, sharing: $0, runActive: active, geo: GeoDataLoader.shared)
            }
        }
        self.init(
            run: run, now: now, showsPanel: showsPanel, timeline: timeline, network: network,
            feed: feed, loader: loader,
            settings: policyClient.map { SessionSettingsModel(client: $0, runId: run.id) },
            tab: tab, changesToReview: changesToReview,
            changesTab: RunChangesTabModel(
                runId: run.id, client: changesClient, didChange: onChangesDecision),
            memoryTab: MemoryTabModel(runId: run.id, loader: loader),
            history: changesClient as? any FileHistoryClient,
            terminalClient: changesClient as? any TerminalClient, onResume: onResume)
    }

    /// For tests: models that are already loaded.
    init(
        run: RunSummary, now: Date, showsPanel: Bool, timeline: RunTimelineModel?,
        network: RunNetworkModel?, feed: EventFeed?, loader: (any EventBlobLoading)? = nil,
        openDetail: Int? = nil, detailStates: [BlobSlot: BlobState] = [:],
        settings: SessionSettingsModel? = nil, tab: Binding<TraceTab> = .constant(.timeline),
        changesToReview: Int = 0, changesTab: RunChangesTabModel? = nil,
        memoryTab: MemoryTabModel? = nil, trace: RunTraceModel = RunTraceModel(),
        history: (any FileHistoryClient)? = nil, terminalClient: (any TerminalClient)? = nil,
        terminalPreview: String? = nil, onResume: (() -> Void)? = nil
    ) {
        self.onResume = onResume
        self.history = history
        self.terminalClient = terminalClient
        self.terminalPreview = terminalPreview
        // One range for the whole page: a change of it reaches every tab's rows.
        trace.observeRange { range in
            timeline?.timeRange = range
            network?.timeRange = range
        }
        self._traceModel = State(initialValue: trace)
        self._memoryTab = State(initialValue: memoryTab)
        self._tab = tab
        self.changesToReview = changesToReview
        self._changesTab = State(initialValue: changesTab)
        self._settings = State(initialValue: settings)
        self.run = run
        self.now = now
        self.showsPanel = showsPanel
        self.loader = loader
        self._timeline = State(initialValue: timeline)
        self._network = State(initialValue: network)
        self._feed = State(initialValue: feed)
        self._detailId = State(initialValue: openDetail)
        self.initialDetailStates = detailStates
    }

    private var runActive: Bool { Formatting.isActive(run.state) }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            trace
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if showsPanel {
                separator
                panel
                    .frame(width: ShellPanelMetrics.idealWidth)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onAppear { feed?.show(runActive: runActive) }
        .onChange(of: PanelKey(run: run, now: now, inline: showsPanel), initial: true) {
            publishPanel()
        }
        .onDisappear { rightPanel?.clear(owner: panelOwner) }
        // The settings are read again as events arrive, and when the run ends.
        .task(id: SettingsKey(count: feed?.events.count ?? 0, active: runActive)) {
            await settings?.load()
        }
        .onDisappear { feed?.hide() }
        .onChange(of: runActive) { feed?.show(runActive: runActive) }
        .sheet(isPresented: detailShown) { detailSheet }
    }

    // MARK: The window of a row (ruling E28)

    private var detailShown: Binding<Bool> {
        Binding(get: { detailId != nil }, set: { if !$0 { detailId = nil } })
    }

    /// The ids of the rows of the open tab, for Previous and Next.
    private var detailIds: [Int] {
        switch tab {
        case .timeline: timeline?.rows.map(\.id) ?? []
        case .network: network?.rows.map(\.id) ?? []
        case .terminal, .changes, .memory: []
        }
    }

    @ViewBuilder private var detailSheet: some View {
        if let feed, let id = detailId {
            RunEventDetail(
                feed: feed, eventId: id, ids: detailIds, loader: loader,
                initialStates: initialDetailStates, onSelect: { detailId = $0 },
                onClose: { detailId = nil })
        }
    }

    private var separator: some View {
        Rectangle().fill(Color.av.separator).frame(width: 1).frame(maxHeight: .infinity)
    }

    // MARK: The trace

    private var trace: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            PillTabBar(
                tabs: TraceTab.allCases.map {
                    PillTab(id: $0, title: title(for: $0), symbol: symbol(for: $0))
                },
                selection: $tab)
            tabContent
                // Finding F6: a tab gets exactly the space below the tab bar, never more. A tab
                // whose least size is larger is cut here, so the window, the run list and the
                // panels never move; each tab scrolls its own long content.
                .frame(
                    minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity,
                    alignment: .topLeading
                )
                .clipped()
        }
        .padding(.horizontal, Tokens.Spacing.l)
    }

    @ViewBuilder private var tabContent: some View {
        Group {
            switch tab {
            case .terminal:
                RunTerminalTab(
                    run: run, client: terminalClient, preview: terminalPreview,
                    onResume: onResume)
            case .timeline:
                if let timeline {
                    RunTimelineTab(
                        model: timeline, runActive: runActive, events: feed?.events ?? [],
                        trace: traceModel, highlightHosts: network?.selectedPlaceHosts ?? [],
                        onOpen: { detailId = $0 })
                } else {
                    RunTabPlaceholder()
                }
            case .network:
                if let network {
                    RunNetworkTab(
                        model: network, runActive: runActive, trace: traceModel,
                        onOpen: { detailId = $0 })
                } else {
                    RunTabPlaceholder()
                }
            case .changes:
                RunChangesContent(
                    model: changesTab, onLater: { tab = .timeline }, range: traceModel.timeRange,
                    writes: FileWrites.writes(from: feed?.events ?? []),
                    endedTurns: LiveChanges.endedTurns(events: feed?.events ?? []),
                    liveMarker: LiveChanges.liveMarker(events: feed?.events ?? []),
                    onShowAll: { traceModel.clearRange() }, history: history,
                    events: feed?.events ?? [])
            case .memory:
                if let memoryTab {
                    MemoryTabView(
                        model: memoryTab, events: feed?.events ?? [], range: traceModel.timeRange,
                        history: history, runId: run.id, onShowAll: { traceModel.clearRange() })
                } else {
                    RunTabPlaceholder()
                }
            }
        }
    }

    private func title(for tab: TraceTab) -> String {
        tab == .changes
            ? RunChangesTabText.title(toReview: max(changesToReview, changesTab?.liveCount ?? 0))
            : tab.rawValue
    }

    private func symbol(for tab: TraceTab) -> String {
        if tab == .changes { return "plusminus.circle" }
        if tab == .memory { return "brain" }
        if tab == .terminal { return "terminal" }
        return Tokens.Icons.runTabs.first { $0.item == tab.rawValue }?.symbol ?? "circle"
    }

    // MARK: The session panel

    private var panel: RunSessionPanel {
        RunSessionPanel(run: run, now: now, feed: feed, settings: settings)
    }

    /// Puts the session panel into the window's right panel.
    private func publishPanel() {
        guard !showsPanel, let rightPanel else { return }
        rightPanel.show(AnyView(panel), owner: panelOwner)
    }

    /// What the published panel shows; a change of it publishes the panel again.
    private struct PanelKey: Equatable {
        let run: RunSummary
        let now: Date
        let inline: Bool
    }

    private struct SettingsKey: Hashable {
        let count: Int
        let active: Bool
    }
}

/// The session panel of a run: the context meter, the numbers and the settings. It reads the
/// page's shared feed, so it stays live wherever it is drawn.
struct RunSessionPanel: View {
    let run: RunSummary
    let now: Date
    let feed: EventFeed?
    let settings: SessionSettingsModel?

    private var use: SessionUse { SessionUse(events: feed?.events ?? []) }

    var body: some View {
        let use = use
        return AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
                SessionPanel(
                    meter: ContextMeter(
                        fraction: use.contextFraction, detail: meterDetail(use),
                        percent: use.contextFraction.map(SessionText.percent)),
                    agentRows: use.agentLines.map(Self.row),
                    hostRows: use.hostLines(duration: durationText).map(Self.row),
                    agentNote: use.hasAgentNumbers ? nil : SessionText.laterVersion
                )
                settingsPart
            }
            .padding(.horizontal, Tokens.Spacing.l)
            .padding(.bottom, Tokens.Spacing.l)
        }
        .accessibilityLabel("Session")
    }

    private func meterDetail(_ use: SessionUse) -> String? {
        guard let used = use.contextTokens, let window = use.contextWindow else { return nil }
        return "\(SessionText.compact(used)) of \(SessionText.tokens(window))"
    }

    private static func row(_ line: SessionLine) -> KeyValueRow {
        KeyValueRow(key: line.key, value: line.value)
    }

    @ViewBuilder private var settingsPart: some View {
        if let settings {
            SessionSettingsView(model: settings)
        }
    }

    private var durationText: String? {
        guard let start = run.startedAt else { return nil }
        let end = run.endedAt.map(Formatting.date(from:)) ?? now
        return SessionText.duration(end.timeIntervalSince(Formatting.date(from: start)))
    }
}

/// The size of the run list column of the session page.
enum RunsLayout {
    static let sideColumnWidth: CGFloat = 260
}

/// The text of a tab when the app has no daemon to ask.
struct RunTabPlaceholder: View {
    var body: some View {
        Text("The record of this run is not available because the daemon is not reachable.")
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
    }
}
