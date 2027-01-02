import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import UniformTypeIdentifiers

/// The tabs of the trace, in the order of the tab bar: the five used in most runs come first
/// (change 3). Changes holds what the Review page holds for this run.
enum TraceTab: String, CaseIterable, Hashable {
    /// The run's terminal: first, and the tab a run opens in.
    case terminal = "Terminal"
    case changes = "Changes"
    case timeline = "Timeline"
    case network = "Network"
    /// The run's browser: its tabs, the latest picture and the person's control.
    case browser = "Browser"
    /// The run's context: now, over time, its parts and its settings.
    case context = "Context"
    /// The writes to the agent's memory, from its own tool calls.
    case memory = "Memory"
    /// The containers of the run's VM and their logs.
    case containers = "Containers"
    /// The run's settings, saved for the project.
    case settings = "Settings"
}

/// The middle and right columns of trace mode: the trace with its switch, and the
/// session panel. The Timeline, the Network tab and the panel read one shared `EventFeed`; the
/// panel is a pure function of its events (`SessionUse`). The panel goes to the Runs page's right
/// panel column when the page gives one.
struct RunTracePage: View {
    let run: RunSummary
    let now: Date
    /// Draws the session panel in a column of the trace itself. The app passes false and the
    /// panel shows in the Runs page's right panel column; render tests that build the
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
    /// The Settings tab; nil with no daemon.
    @State private var settingsTab: RunSettingsModel?
    @State private var timeline: RunTimelineModel?
    @State private var network: RunNetworkModel?
    /// The one feed of the open run: every kind, shared by the three readers.
    @State private var feed: EventFeed?
    @State private var detailId: Int?
    /// The permissions of the run, read from the daemon; nil with no daemon.
    @State private var settings: SessionSettingsModel?
    /// The "Keep running" card of the panel; nil with no daemon.
    @State private var keepRunning: KeepRunningModel?
    /// The live folder of a run on a cluster.
    @State private var folder: RunFolderModel
    private let initialDetailStates: [BlobSlot: BlobState]
    /// The groups of the session settings that are open at first; none but in a test.
    private let openGroups: Set<String>
    /// The daemon's file history, for the History controls of Changes and Memory.
    private let history: (any FileHistoryClient)?
    /// The daemon's terminal calls, for the Terminal tab; nil with no daemon.
    private let terminalClient: (any TerminalClient)?
    /// For tests: a fixed text in place of the live terminal.
    private let terminalPreview: String?
    /// Resumes the ended run from the Terminal tab's Play; nil when it cannot.
    private let onResume: (() -> Void)?
    /// Deletes the ended run after the Terminal card's confirmation; nil when the page cannot.
    private let onDelete: (() -> Void)?
    /// Files dropped on the page or pasted in the terminal; nil with no daemon.
    @State private var fileDrop: RunFileDrop?
    /// The shell terminals of the Terminal tab; nil with no daemon.
    private let shells: RunShells?
    /// The call behind "Take the Mac's"; nil with no daemon.
    private let macSync: (any MacSyncClient)?
    @State private var contextFiles: ContextFilesModel?
    @State private var contextTools: RunToolsModel?
    @State private var contextSift: ContextSiftModel?
    /// The Containers tab; nil with no daemon.
    @State private var containers: RunContainersModel?
    /// The Browser tab; nil with no daemon.
    @State private var browser: RunBrowserModel?
    /// The run whose agent keeps retrying blocked requests, read again as events arrive.
    @State private var stuckRun: StuckRun?
    /// The Runs page's right panel; nil outside the Runs page.
    @Environment(RightPanelSlot.self) private var rightPanel: RightPanelSlot?
    /// Marks this page's content in the right panel.
    @State private var panelOwner = UUID()

    init(
        run: RunSummary, client: (any EventsClient)?, now: Date, showsPanel: Bool,
        tab: Binding<TraceTab>, changesToReview: Int = 0, changesClient: (any ChangesClient)? = nil,
        onChangesDecision: (@MainActor () -> Void)? = nil,
        loader: (any EventBlobLoading)? = nil, policyClient: (any RunPolicyClient)? = nil,
        onResume: (() -> Void)? = nil, onDelete: (() -> Void)? = nil, shells: RunShells? = nil,
        onOpenRun: (@MainActor (String) -> Void)? = nil
    ) {
        let active = Formatting.isActive(run.state)
        // What only a run on this Mac has. A cluster run gets no button for it.
        let here = run.place == nil ? changesClient : nil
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
            memoryTab: MemoryTabModel(
                runId: run.id, loader: loader,
                files: (here as? any RunMemoryClient).map {
                    RunMemoryModel(runId: run.id, client: $0)
                }),
            history: changesClient as? any FileHistoryClient,
            terminalClient: changesClient as? any TerminalClient,
            onResume: run.place == nil ? onResume : nil,
            onDelete: onDelete,
            fileDrop: (here as? any FileImportClient).map {
                RunFileDrop(runId: run.id, projectPath: run.cwd, client: $0)
            }, shells: run.place == nil ? shells : nil,
            settingsTab: (here as? any RunSettingsClient).map {
                RunSettingsModel(
                    runId: run.id, projectPath: run.cwd, client: $0, agentId: run.agentId,
                    golden: changesClient as? any GoldenImagesClient)
            },
            contextFiles: (here as? any ContextFilesClient).map {
                ContextFilesModel(runId: run.id, client: $0)
            },
            contextTools: (here as? any RunToolsClient).map {
                let tools = RunToolsModel(
                    runId: run.id, projectRoot: run.cwd, runActive: active, client: $0)
                tools.onRestarted = onOpenRun
                return tools
            },
            contextSift: (here as? any ContextSiftClient).map {
                ContextSiftModel(runId: run.id, client: $0)
            },
            macSync: here as? any MacSyncClient,
            containers: (here as? any RunContainersClient).map {
                RunContainersModel(client: $0, runId: run.id, runActive: active)
            },
            browser: (here as? any RunBrowserClient).map {
                RunBrowserModel(client: $0, runId: run.id, runActive: active)
            },
            keepRunning: (run.place == nil ? policyClient as? any KeepRunningClient : nil).map {
                KeepRunningModel(client: $0, run: run)
            }, places: changesClient as? any PlacesClient)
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
        onDelete: (() -> Void)? = nil, fileDrop: RunFileDrop? = nil, shells: RunShells? = nil,
        settingsTab: RunSettingsModel? = nil, contextFiles: ContextFilesModel? = nil,
        contextTools: RunToolsModel? = nil, contextSift: ContextSiftModel? = nil,
        macSync: (any MacSyncClient)? = nil, containers: RunContainersModel? = nil,
        browser: RunBrowserModel? = nil, keepRunning: KeepRunningModel? = nil,
        places: (any PlacesClient)? = nil, openGroups: Set<String> = []
    ) {
        self.openGroups = openGroups
        self._folder = State(initialValue: RunFolderModel(runId: run.id, client: places))
        self._keepRunning = State(initialValue: keepRunning)
        self.macSync = macSync
        self._containers = State(initialValue: containers)
        self._browser = State(initialValue: browser)
        self._contextFiles = State(initialValue: contextFiles)
        self._contextTools = State(initialValue: contextTools)
        self._contextSift = State(initialValue: contextSift)
        self._settingsTab = State(initialValue: settingsTab)
        self.shells = shells
        self.onResume = onResume
        self.onDelete = onDelete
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
    /// A run that ended without ever starting has no record to show.
    private var neverStarted: Bool { run.startedAt == nil && !runActive }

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
            // The live mode of a newer summary.
            settings?.update(from: run)
            keepRunning?.update(from: run)
            publishPanel()
        }
        .onDisappear { rightPanel?.clear(owner: panelOwner) }
        .task(id: runActive) { await keepRunning?.load() }
        // The tool switches stop once the run ends.
        .onChange(of: runActive) { contextTools?.runActive = runActive }
        // The settings are read again as events arrive, and when the run ends.
        .task(id: SettingsKey(count: feed?.events.count ?? 0, active: runActive)) {
            await settings?.load()
            // The panel's Context size row needs the run's settings before the Settings tab
            // is opened.
            if settingsTab?.isLoaded == false { await settingsTab?.load() }
            // A project server's switch needs the run to limit its MCP servers.
            if let settingsTab, settingsTab.isLoaded {
                contextTools?.projectLimited = settingsTab.mcpAllowState != .notSet
            }
        }
        .onDisappear { feed?.hide() }
        .onChange(of: runActive) { feed?.show(runActive: runActive) }
        .sheet(isPresented: detailShown) { detailSheet }
        // Every tab takes a drop of files or a picture.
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
        // The count and the newest id: the feed keeps at most 10,000 events.
        .onChange(
            of: StuckKey(count: feed?.events.count ?? 0, last: feed?.events.last?.id ?? 0),
            initial: true
        ) {
            stuckRun = StuckRunNotice.latest(in: feed?.events ?? [])
        }
    }

    // MARK: Files into the run

    private var dropTargeted: Binding<Bool> {
        Binding(
            get: { fileDrop?.isTargeted ?? false },
            set: { fileDrop?.isTargeted = $0 })
    }

    @ViewBuilder private var dropHighlight: some View {
        if fileDrop?.isTargeted == true {
            RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(Color.av.focusRing, lineWidth: 2)
                .allowsHitTesting(false)
        }
    }

    /// The line under the tab bar: copying, or text that waits for the terminal. A refusal
    /// rises from the bottom as a toast.
    @ViewBuilder private var fileDropLine: some View {
        if let fileDrop {
            if fileDrop.failureText == nil, let line = fileDrop.phase.line {
                dropLine(line, symbol: "arrow.down.doc")
            } else if fileDrop.pendingText != nil {
                dropLine(
                    "The paths are typed when the terminal is attached.",
                    symbol: Tokens.Icons.State.waiting.symbol)
            }
        }
    }

    private func dropLine(_ text: String, symbol: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .avStyle("body")
        .foregroundStyle(Color.av.textPrimary)
        .accessibilityElement(children: .combine)
    }

    /// Hands the dropped files, in the order of the drop, or else the dropped picture to the
    /// model.
    private func take(_ providers: [NSItemProvider]) {
        guard let fileDrop else { return }
        fileDrop.drop(providers: providers, running: run.state == .running)
    }

    // MARK: The window of a row

    private var detailShown: Binding<Bool> {
        Binding(get: { detailId != nil }, set: { if !$0 { detailId = nil } })
    }

    /// The ids of the rows of the open tab, for Previous and Next.
    private var detailIds: [Int] {
        switch tab {
        case .timeline: timeline?.rows.map(\.id) ?? []
        case .network: network?.rows.map(\.id) ?? []
        case .terminal, .browser, .containers, .changes, .memory, .context, .settings: []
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

    /// The shell terminals are a docked panel at the bottom of the page, on every tab,
    /// like the side panels. Its toggle sits in the panel's top row while it is open, and in the
    /// foot line of the terminal's card while it is closed.
    private var trace: some View {
        GeometryReader { geometry in
            let total = geometry.size.height
            let shown = shellPanelShown
            let panelHeight =
                shown ? total * (shells?.share(of: run.id) ?? RunShells.defaultShare) : 0
            VStack(spacing: 0) {
                traceBody
                if tab == .terminal, shown, let shells {
                    ShellPartDivider(shells: shells, runId: run.id, available: total)
                    RunShellPanel(shells: shells, run: run, preview: terminalPreview != nil)
                        .frame(height: panelHeight)
                } else if tab == .browser, let browser {
                    // In the Browser tab the same place opens the console drawer.
                    RunBrowserConsoleDrawer(model: browser, available: total)
                }
            }
        }
        // A run that ended closes its shell terminals.
        .onChange(of: run.state) { shells?.update(runId: run.id, state: run.state) }
    }

    private var shellPanelShown: Bool {
        guard let shells else { return false }
        return run.state == .running && shells.isShown(run.id)
    }

    private var traceBody: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            // The bar fits itself to the width: icons for the last tabs, then a menu.
            tabBar
                // The page opens on the tab of the run before it, which this one may not have.
                .onAppear { if hiddenTabs.contains(tab) { tab = .terminal } }
            RunPlaceNotices(run: run, folder: folder)
            fileDropLine
            macCopyNoticeLine
            stuckNoticeLine
            tabContent
                // A tab gets exactly the space below the tab bar, never more. A tab
                // whose least size is larger is cut here, so the window, the run list and the
                // panels never move; each tab scrolls its own long content.
                .frame(
                    minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity,
                    alignment: .topLeading
                )
                .clipped()
        }
        // The page gives the trace its margins; only the panel drawn beside it needs a gap here.
        .padding(.trailing, showsPanel ? Tokens.Spacing.l : 0)
    }

    /// The tabs that a cluster run has nothing for.
    private var hiddenTabs: Set<TraceTab> {
        run.place == nil ? [] : [.browser, .containers, .settings]
    }

    private var tabBar: some View {
        PillTabBar(
            tabs: TraceTab.allCases.filter { !hiddenTabs.contains($0) }.map {
                PillTab(
                    id: $0, title: $0.rawValue, symbol: symbol(for: $0),
                    count: $0 == .changes ? toReview : nil)
            },
            selection: $tab)
    }

    @ViewBuilder private var tabContent: some View {
        Group {
            switch tab {
            case .terminal:
                RunTerminalTab(
                    run: run, client: terminalClient, preview: terminalPreview,
                    onResume: onResume, onDelete: onDelete, fileDrop: fileDrop,
                    shells: shells)
            case .timeline:
                if let timeline {
                    RunTimelineTab(
                        model: timeline, runActive: runActive, events: feed?.events ?? [],
                        trace: traceModel, highlightHosts: network?.selectedPlaceHosts ?? [],
                        onOpen: { detailId = $0 }, neverStarted: neverStarted)
                } else {
                    RunTabPlaceholder()
                }
            case .network:
                if let network {
                    RunNetworkTab(
                        model: network, runActive: runActive, trace: traceModel,
                        blockList: settingsTab, onOpen: { detailId = $0 },
                        neverStarted: neverStarted)
                } else {
                    RunTabPlaceholder()
                }
            case .browser:
                if let browser {
                    RunBrowserTab(model: browser, runActive: runActive)
                } else {
                    RunTabPlaceholder()
                }
            case .containers:
                if let containers {
                    RunContainersTab(model: containers, runActive: runActive, now: now)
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
                        history: history, runId: run.id, neverStarted: neverStarted,
                        runActive: runActive, onShowAll: { traceModel.clearRange() })
                } else {
                    RunTabPlaceholder()
                }
            case .context:
                if let feed {
                    wideEnough {
                        RunContextTab(
                            events: feed.events, loaded: feed.hasLoaded, files: contextFiles,
                            neverStarted: neverStarted,
                            runActive: runActive,
                            tools: contextTools,
                            sift: contextSift)
                    }
                } else {
                    RunTabPlaceholder()
                }
            case .settings:
                if let settingsTab {
                    wideEnough {
                        RunSettingsTab(
                            model: settingsTab,
                            events: feed?.events ?? [])
                    }
                } else {
                    RunTabPlaceholder()
                }
            }
        }
    }

    /// A tab whose rows need more width than the page gives is laid out at its least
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

    /// The newest notice of a changed Mac copy; a notice with count 0 hides it.
    @ViewBuilder private var macCopyNoticeLine: some View {
        if let notice = MacCopyNotice.latest(in: feed?.events ?? []) {
            MacCopyNoticeLine(notice: notice, onTake: takeMacVersion)
        }
    }

    /// "Take the Mac's" of one conflict: nil when it worked, else the reason in plain words.
    private var takeMacVersion: (@MainActor (String) async -> String?)? {
        guard let client = macSync else { return nil }
        let runId = run.id
        return { path in
            do {
                try await client.takeMacVersion(runId: runId, path: path)
                return nil
            } catch {
                return (error as? AviaryError)?.message ?? "The Mac's version could not be taken."
            }
        }
    }

    /// The gateway blocks the agent's requests again and again: the run cannot go on.
    @ViewBuilder private var stuckNoticeLine: some View {
        if runActive, let stuckRun {
            StuckRunNoticeLine(text: StuckRunNotice.text(stuckRun), onOpen: { tab = .network })
        }
    }

    /// The files that wait for a decision, beside the word Changes.
    private var toReview: Int { max(changesToReview, changesTab?.liveCount ?? 0) }

    private func symbol(for tab: TraceTab) -> String {
        let thing: Tokens.Icons.Thing =
            switch tab {
            case .terminal: .terminal
            case .changes: .changes
            case .timeline: .timeline
            case .network: .network
            case .browser: .browser
            case .context: .context
            case .memory: .memory
            case .containers: .containers
            case .settings: .runSettings
            }
        return thing.symbol
    }

    // MARK: The session panel

    private var panel: RunSessionPanel {
        RunSessionPanel(
            run: run, now: now, feed: feed, settings: settings, keepRunning: keepRunning,
            loader: loader, openGroups: openGroups)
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

/// The page's drop target for files and pictures. A picture of the page (render tests,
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

    /// The least width of the run's place between the columns: the tabs' least
    /// width and the gap at each side.
    static let leastRunWidth: CGFloat = Tokens.Panel.leastTabWidth + 2 * Tokens.Spacing.l

    /// The least width of the page's row that holds the run list at its least width, the run
    /// and the right panel, with the two separators.
    static let bothSidesWidth: CGFloat =
        ShellPanelMetrics.minWidth + 1 + leastRunWidth + 1 + Tokens.Panel.width

    /// The run list's width in a row of the given width: its own width, narrowed
    /// down to the panels' least width when the run would get less than its least width.
    static func listWidth(row: CGFloat, panel: Bool) -> CGFloat {
        let others = leastRunWidth + 1 + (panel ? Tokens.Panel.width + 1 : 0)
        return min(sideColumnWidth, max(ShellPanelMetrics.minWidth, row - others))
    }

    /// Which columns show in a row of the given width. When both are asked for and
    /// the row is too narrow for both and the run's least width, only `keep` shows: the run
    /// keeps its least width and never scrolls sideways.
    static func shownSides(
        width: CGFloat, list: Bool, panel: Bool, keep: ShellSide
    ) -> (list: Bool, panel: Bool) {
        guard list, panel, width < bothSidesWidth else { return (list, panel) }
        return keep == .runList ? (true, false) : (false, true)
    }
}

/// A tab while the background service is away: why, and the way to try again.
struct RunTabPlaceholder: View {
    static let reason = "Aviary cannot reach its background service."
    @Environment(\.retryService) private var retryService

    var body: some View {
        ProblemStateView(
            .offline, title: "This tab is not available now",
            message: Self.reason, kept: "The run and its record are not changed.",
            actionTitle: retryService == nil ? nil : "Try again", action: retryService
        )
        .fillsPage()
    }
}

private struct RetryServiceKey: EnvironmentKey {
    static var defaultValue: (() -> Void)? { nil }
}

private struct ShowBuildKey: EnvironmentKey {
    static var defaultValue: (() -> Void)? { nil }
}

extension EnvironmentValues {
    /// Opens the build of the Linux image; nil while none is built, and where no page gives it.
    var showBuild: (() -> Void)? {
        get { self[ShowBuildKey.self] }
        set { self[ShowBuildKey.self] = newValue }
    }

    /// Looks for the background service again, as the notice of the window does; nil where no page
    /// gives it.
    var retryService: (() -> Void)? {
        get { self[RetryServiceKey.self] }
        set { self[RetryServiceKey.self] = newValue }
    }
}

/// The key that reads the stuck run again: new events.
private struct StuckKey: Equatable {
    let count: Int
    let last: Int
}

/// The notice of a run whose requests the gateway keeps blocking.
struct StuckRunNoticeLine: View {
    static let title = "This run is stuck"
    static let open = "Open Network"

    let text: String
    let onOpen: () -> Void

    var body: some View {
        NoticeCard(
            title: Self.title, message: text, symbol: Tokens.Icons.State.warning.symbol,
            tone: Color.av.relaxed
        ) {
            Button(Self.open, action: onOpen).buttonStyle(.secondaryPill)
        }
    }
}
