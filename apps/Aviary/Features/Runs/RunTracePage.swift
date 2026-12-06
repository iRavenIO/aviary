import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import UniformTypeIdentifiers

/// The tabs of the trace. Changes holds what the Review page holds for this run (ruling E38).
enum TraceTab: String, CaseIterable, Hashable {
    /// The run's terminal: first, and the tab a run opens in (ruling E75).
    case terminal = "Terminal"
    case timeline = "Timeline"
    case network = "Network"
    case changes = "Changes"
    /// The writes to the agent's memory, from its own tool calls.
    case memory = "Memory"
    /// The run's context: now, over time, its parts and its settings (ruling X1 of the context
    /// plan).
    case context = "Context"
    /// The run's settings, saved for the project (ruling L1 of the wave 12 plan).
    case settings = "Settings"
}

/// The middle and right columns of trace mode (ruling E14): the trace with its switch, and the
/// session panel. The Timeline, the Network tab and the panel read one shared `EventFeed`; the
/// panel is a pure function of its events (`SessionUse`). The panel goes to the Runs page's right
/// panel column (ruling H1) when the page gives one.
struct RunTracePage: View {
    let run: RunSummary
    let now: Date
    /// Draws the session panel in a column of the trace itself. The app passes false and the
    /// panel shows in the Runs page's right panel column (ruling H1); render tests that build the
    /// trace themselves pass true.
    let showsPanel: Bool
    let loader: (any EventBlobLoading)?
    @Binding var tab: TraceTab
    /// Files of this run that wait for a decision, for the label of the Changes tab.
    let changesToReview: Int
    @State private var changesTab: RunChangesTabModel?
    /// The range, the mode and the window of the lanes: one for all the pages of the run.
    @State private var traceModel: RunTraceModel
    @State private var memoryTab: MemoryTabModel?
    /// The Settings tab (ruling L1); nil with no daemon.
    @State private var settingsTab: RunSettingsModel?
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
    /// Files dropped on the page or pasted in the terminal (ruling I3); nil with no daemon.
    @State private var fileDrop: RunFileDrop?
    /// The shell terminals of the Terminal tab (ruling J3); nil with no daemon.
    private let shells: RunShells?
    /// The suggestions of the Context tab (ruling X10); nil with no daemon.
    @State private var advice: ContextSuggestionsModel?
    /// The agent's commands of the Context tab, typed by the daemon (amendment C47); nil with
    /// no daemon.
    @State private var commandSender: ContextCommandSender?
    @State private var contextFiles: ContextFilesModel?
    /// The agent's compact and clear commands, from its bundled definition.
    @State private var commands: ContextAgentCommands?
    /// The whole run's context, user and lifecycle events for the suggestion rules (review M3).
    @State private var ruleEvents: ContextRuleEvents?
    /// The notices of the warn and act marks (ruling X8).
    private let markNotices: ContextMarkNotices
    /// The run whose agent keeps retrying blocked requests, read again as events arrive.
    @State private var stuckRun: StuckRun?
    /// The Runs page's right panel (ruling H1); nil outside the Runs page.
    @Environment(RightPanelSlot.self) private var rightPanel: RightPanelSlot?
    /// Marks this page's content in the right panel.
    @State private var panelOwner = UUID()

    init(
        run: RunSummary, client: (any EventsClient)?, now: Date, showsPanel: Bool,
        tab: Binding<TraceTab>, changesToReview: Int = 0, changesClient: (any ChangesClient)? = nil,
        onChangesDecision: (@MainActor () -> Void)? = nil,
        loader: (any EventBlobLoading)? = nil, policyClient: (any RunPolicyClient)? = nil,
        onResume: (() -> Void)? = nil, shells: RunShells? = nil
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
            settings: policyClient.map {
                SessionSettingsModel(
                    client: $0, runId: run.id, agentId: run.agentId,
                    startPermissionMode: run.startPermissionMode,
                    permissionMode: run.permissionMode,
                    permissionModeAsked: run.permissionModeAsked)
            },
            tab: tab, changesToReview: changesToReview,
            changesTab: RunChangesTabModel(
                runId: run.id, client: changesClient, didChange: onChangesDecision),
            memoryTab: MemoryTabModel(runId: run.id, loader: loader),
            history: changesClient as? any FileHistoryClient,
            terminalClient: changesClient as? any TerminalClient, onResume: onResume,
            fileDrop: (changesClient as? any FileImportClient).map {
                RunFileDrop(runId: run.id, projectPath: run.cwd, client: $0)
            }, shells: shells,
            settingsTab: (changesClient as? any RunSettingsClient).map {
                RunSettingsModel(
                    runId: run.id, projectPath: run.cwd, client: $0, agentId: run.agentId,
                    golden: changesClient as? any GoldenImagesClient)
            },
            advice: (changesClient as? any AdviceClient).map {
                ContextSuggestionsModel(runId: run.id, client: $0)
            },
            commandSender: (changesClient as? any ContextCommandClient).map {
                ContextCommandSender(runId: run.id, client: $0)
            },
            ruleEvents: client.map { ContextRuleEvents(runId: run.id, client: $0) },
            contextFiles: (changesClient as? any ContextFilesClient).map {
                ContextFilesModel(runId: run.id, client: $0)
            })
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
        terminalPreview: String? = nil, onResume: (() -> Void)? = nil,
        fileDrop: RunFileDrop? = nil, shells: RunShells? = nil,
        settingsTab: RunSettingsModel? = nil, advice: ContextSuggestionsModel? = nil,
        commandSender: ContextCommandSender? = nil, commands: ContextAgentCommands? = nil,
        markNotices: ContextMarkNotices = .shared, ruleEvents: ContextRuleEvents? = nil,
        contextFiles: ContextFilesModel? = nil
    ) {
        self._contextFiles = State(initialValue: contextFiles)
        self._ruleEvents = State(initialValue: ruleEvents)
        self._settingsTab = State(initialValue: settingsTab)
        self._advice = State(initialValue: advice)
        self._commandSender = State(initialValue: commandSender)
        self._commands = State(initialValue: commands)
        self.markNotices = markNotices
        self.shells = shells
        self.onResume = onResume
        self._fileDrop = State(initialValue: fileDrop)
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
                    .shellPanelWidth(.trailing)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onAppear { feed?.show(runActive: runActive) }
        .onChange(of: PanelKey(run: run, now: now, inline: showsPanel), initial: true) {
            // Amendment C66, tier 2: the live mode of a newer summary.
            settings?.update(from: run)
            publishPanel()
        }
        .onDisappear { rightPanel?.clear(owner: panelOwner) }
        // The settings are read again as events arrive, and when the run ends.
        .task(id: SettingsKey(count: feed?.events.count ?? 0, active: runActive)) {
            await settings?.load()
            // The panel's Context size row needs the run's settings before the Settings tab
            // is opened (owner's test, 6 December 2026).
            if settingsTab?.isLoaded == false { await settingsTab?.load() }
        }
        .onDisappear { feed?.hide() }
        .onChange(of: runActive) { feed?.show(runActive: runActive) }
        .sheet(isPresented: detailShown) { detailSheet }
        // Rulings I3 and L11: every tab takes a drop of files or a picture.
        .modifier(
            FileDropTarget(targeted: dropTargeted) { providers in
                guard fileDrop != nil else { return false }
                take(providers)
                return true
            }
        )
        .overlay { dropHighlight }
        .toast(fileDrop?.failureText, token: fileDrop?.failures ?? 0)
        // Files taken while no terminal was attached: the Terminal tab types them.
        .onChange(of: fileDrop?.pendingText != nil) { _, waiting in
            if waiting { tab = .terminal }
        }
        // Waiting text belongs to this run while it is Running and the page is open.
        .onChange(of: run.state) { _, state in
            if state != .running {
                fileDrop?.dropPending()
            }
        }
        .onDisappear {
            fileDrop?.dropPending()
        }
        // The agent's commands come from its definition in the app's bundle; the daemon types
        // them and checks the gate itself (amendment C47).
        // Review M3: the rules read the whole run, after the newest event read so far. The
        // newest id, not the count: the feed keeps at most 10,000 events.
        .task(id: feed?.events.last?.id ?? 0) { await ruleEvents?.load() }
        .task(id: run.agentId) {
            if commands == nil { commands = ContextAgentCommands.bundled(agentId: run.agentId) }
        }
        // Ruling X8: a notice at the warn and act marks, once per mark per run.
        .onChange(
            of: MarkKey(count: feed?.events.count ?? 0, loaded: settingsTab?.isLoaded ?? false),
            initial: true
        ) {
            updateMarkNotice()
        }
        // The count and the newest id: the feed keeps at most 10,000 events.
        .onChange(
            of: StuckKey(count: feed?.events.count ?? 0, last: feed?.events.last?.id ?? 0),
            initial: true
        ) {
            stuckRun = StuckRunNotice.latest(in: feed?.events ?? [])
        }
    }

    // MARK: Files into the run (ruling I3)

    private var dropTargeted: Binding<Bool> {
        Binding(
            get: { fileDrop?.isTargeted ?? false },
            set: { fileDrop?.isTargeted = $0 })
    }

    @ViewBuilder private var dropHighlight: some View {
        if fileDrop?.isTargeted == true {
            RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(Color.av.accent, lineWidth: 2)
                .allowsHitTesting(false)
        }
    }

    /// The line under the tab bar: copying, or text that waits for the terminal. A refusal
    /// rises from the bottom as a toast (owner's request, 6 December 2026).
    @ViewBuilder private var fileDropLine: some View {
        if let fileDrop {
            if fileDrop.failureText == nil, let line = fileDrop.phase.line {
                Text(line)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if fileDrop.pendingText != nil {
                Text("The paths are typed when the terminal is attached.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    /// Hands the dropped files, in the order of the drop, or else the dropped picture to the
    /// model (ruling L11).
    private func take(_ providers: [NSItemProvider]) {
        guard let fileDrop else { return }
        fileDrop.drop(providers: providers, running: run.state == .running)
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
        case .terminal, .changes, .memory, .context, .settings: []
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
        VStack(spacing: 0) {
            traceBody
            // Ruling K3: the shell terminals' toggle in a thin row at the page's bottom, on the
            // Terminal tab only.
            if tab == .terminal {
                ShellBottomBar(shells: shells, run: run)
            }
        }
    }

    private var traceBody: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            // Seven tabs (with Context) are wider than the page's least width: the bar scrolls
            // sideways when it does not fit (finding F6).
            ViewThatFits(in: .horizontal) {
                tabBar
                AvScroll(.horizontal, showsIndicators: false) { tabBar }
            }
            fileDropLine
            macCopyNoticeLine
            stuckNoticeLine
            contextNoticeLine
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

    private var tabBar: some View {
        PillTabBar(
            tabs: TraceTab.allCases.map {
                PillTab(id: $0, title: title(for: $0), symbol: symbol(for: $0))
            },
            selection: $tab)
    }

    @ViewBuilder private var tabContent: some View {
        Group {
            switch tab {
            case .terminal:
                RunTerminalTab(
                    run: run, client: terminalClient, preview: terminalPreview,
                    onResume: onResume, fileDrop: fileDrop, shells: shells)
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
            case .context:
                if let feed {
                    wideEnough {
                        RunContextTab(
                            events: feed.events, loaded: feed.hasLoaded, settings: settingsTab,
                            runState: run.state, commands: commands ?? .none, advice: advice,
                            sender: commandSender, files: contextFiles,
                            onCommand: { tab = .terminal }, ruleEvents: ruleEvents)
                    }
                } else {
                    RunTabPlaceholder()
                }
            case .settings:
                if let settingsTab {
                    wideEnough {
                        RunSettingsTab(
                            model: settingsTab,
                            choices: RunSettingChoices(
                                models: settings?.modelEntries ?? [],
                                efforts: settings?.policy?.agentEffortLevels ?? []),
                            events: feed?.events ?? [])
                    }
                } else {
                    RunTabPlaceholder()
                }
            }
        }
    }

    /// Task G-3: a tab whose rows need more width than the page gives is laid out at its least
    /// width and scrolls sideways inside its own place; it keeps its own vertical scroll.
    private func wideEnough<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let content = content()
        return GeometryReader { geometry in
            AvScroll(.horizontal) {
                content.frame(
                    width: max(geometry.size.width, Tokens.Panel.leastTabWidth),
                    height: geometry.size.height, alignment: .topLeading)
            }
        }
    }

    /// Ruling L7: the newest notice of a changed Mac copy; a notice with count 0 hides it.
    @ViewBuilder private var macCopyNoticeLine: some View {
        if let notice = MacCopyNotice.latest(in: feed?.events ?? []) {
            MacCopyNoticeLine(notice: notice)
        }
    }

    /// The gateway blocks the agent's requests again and again: the run cannot go on.
    @ViewBuilder private var stuckNoticeLine: some View {
        if runActive, let stuckRun {
            StuckRunNoticeLine(text: StuckRunNotice.text(stuckRun), onOpen: { tab = .network })
        }
    }

    /// Ruling X8: the newest notice of a mark the run's context passed.
    @ViewBuilder private var contextNoticeLine: some View {
        if let mark = markNotices.notice(runId: run.id) {
            ContextMarkNoticeLine(
                text: ContextMarkNotices.text(
                    mark, marks: settingsTab?.contextMarks ?? ContextMarks()),
                act: mark == .act,
                onOpen: { tab = .context },
                onClose: { markNotices.dismiss(runId: run.id) })
        }
    }

    private func updateMarkNotice() {
        guard let feed, let settingsTab, settingsTab.isLoaded else { return }
        let series = ContextSeries(events: feed.events, marks: settingsTab.contextMarks)
        markNotices.update(
            runId: run.id, passedWarn: series.passedWarn, passedAct: series.passedAct,
            active: runActive)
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
        if tab == .settings { return "slider.horizontal.3" }
        if tab == .context { return "gauge.with.dots.needle.33percent" }
        return Tokens.Icons.runTabs.first { $0.item == tab.rawValue }?.symbol ?? "circle"
    }

    // MARK: The session panel

    private var panel: RunSessionPanel {
        RunSessionPanel(
            run: run, now: now, feed: feed, settings: settings, loader: loader,
            runSettings: settingsTab)
    }

    /// Puts the session panel into the Runs page's right panel.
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

/// The page's drop target for files and pictures (rulings I3, L11). A picture of the page (render tests,
/// `avStaticLayout`) has none, because a drop target draws only a placeholder there.
private struct FileDropTarget: ViewModifier {
    let targeted: Binding<Bool>
    let perform: ([NSItemProvider]) -> Bool
    @Environment(\.avStaticLayout) private var staticLayout

    func body(content: Content) -> some View {
        if staticLayout {
            content
        } else {
            content.onDrop(of: [.fileURL, .image], isTargeted: targeted, perform: perform)
        }
    }
}

/// The size of the run list column of the session page.
enum RunsLayout {
    static let sideColumnWidth: CGFloat = 260

    /// The least width of the run's place between the columns (task G-6): the tabs' least
    /// width, the trace's own side paddings and the gap after the run list.
    static let leastRunWidth: CGFloat =
        Tokens.Panel.leastTabWidth + 2 * Tokens.Spacing.l + Tokens.Spacing.l

    /// The least width of the page's row that holds the run list at its least width, the run
    /// and the right panel, with the two separators.
    static let bothSidesWidth: CGFloat =
        ShellPanelMetrics.minWidth + 1 + leastRunWidth + 1 + Tokens.Panel.width

    /// The run list's width in a row of the given width (task G-6): its own width, narrowed
    /// down to the panels' least width when the run would get less than its least width.
    static func listWidth(row: CGFloat, panel: Bool) -> CGFloat {
        let others = leastRunWidth + 1 + (panel ? Tokens.Panel.width + 1 : 0)
        return min(sideColumnWidth, max(ShellPanelMetrics.minWidth, row - others))
    }

    /// Which columns show in a row of the given width (task G-6). When both are asked for and
    /// the row is too narrow for both and the run's least width, only `keep` shows: the run
    /// keeps its least width and never scrolls sideways.
    static func shownSides(
        width: CGFloat, list: Bool, panel: Bool, keep: ShellSide
    ) -> (list: Bool, panel: Bool) {
        guard list, panel, width < bothSidesWidth else { return (list, panel) }
        return keep == .runList ? (true, false) : (false, true)
    }
}

/// The text of a tab when the app has no daemon to ask.
struct RunTabPlaceholder: View {
    var body: some View {
        Text("The record of this run is not available because the daemon is not reachable.")
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
    }
}

/// The key that reads the marks again: new events, or the settings once loaded.
private struct MarkKey: Equatable {
    let count: Int
    let loaded: Bool
}

/// The key that reads the stuck run again: new events.
private struct StuckKey: Equatable {
    let count: Int
    let last: Int
}

/// The notice of a run whose requests the gateway keeps blocking, drawn like the notice of a
/// mark.
struct StuckRunNoticeLine: View {
    static let open = "Open Network"

    let text: String
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.av.errorWord)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .avStyle("caption")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(3)
            Button(Self.open, action: onOpen)
                .buttonStyle(.plain)
                .avStyle("caption")
                .foregroundStyle(Color.av.accent)
        }
        .accessibilityElement(children: .contain)
    }
}

/// The notice of a mark (ruling X8), drawn like the notice of a changed Mac copy.
struct ContextMarkNoticeLine: View {
    let text: String
    let act: Bool
    let onOpen: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Image(systemName: act ? "exclamationmark.triangle" : "gauge.with.dots.needle.67percent")
                .foregroundStyle(act ? Color.av.errorWord : Color.av.degraded)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .avStyle("caption")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(2)
            Button(ContextNoticeText.open, action: onOpen)
                .buttonStyle(.plain)
                .avStyle("caption")
                .foregroundStyle(Color.av.accent)
            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.av.textSecondary)
            .accessibilityLabel(ContextNoticeText.close)
        }
        .accessibilityElement(children: .contain)
    }
}
