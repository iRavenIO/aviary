import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The two tabs of the trace.
enum TraceTab: String, CaseIterable, Hashable {
    case timeline = "Timeline"
    case network = "Network"
}

/// The middle and right columns of trace mode (ruling E14): the trace with its switch, and the
/// session panel. The Timeline, the Network tab and the panel read one shared `EventFeed`; the
/// panel is a pure function of its events (`SessionUse`).
struct RunTracePage: View {
    let run: RunSummary
    let now: Date
    let showsPanel: Bool
    let loader: (any EventBlobLoading)?
    @State private var tab: TraceTab = .timeline
    @State private var timeline: RunTimelineModel?
    @State private var network: RunNetworkModel?
    /// The one feed of the open run: every kind, shared by the three readers.
    @State private var feed: EventFeed?
    @State private var detailId: Int?
    /// The permissions of the run, read from the daemon; nil with no daemon.
    @State private var settings: SessionSettingsModel?
    private let initialDetailStates: [BlobSlot: BlobState]

    init(
        run: RunSummary, client: (any EventsClient)?, now: Date, showsPanel: Bool,
        loader: (any EventBlobLoading)? = nil, policyClient: (any RunPolicyClient)? = nil
    ) {
        let active = Formatting.isActive(run.state)
        let feed = client.map { EventFeed(client: $0, runId: run.id) }
        self.init(
            run: run, now: now, showsPanel: showsPanel,
            timeline: feed.map { RunTimelineModel(sharing: $0, runActive: active) },
            network: client.flatMap { client in
                feed.map { RunNetworkModel(client: client, sharing: $0, runActive: active) }
            },
            feed: feed, loader: loader,
            settings: policyClient.map { SessionSettingsModel(client: $0, runId: run.id) })
    }

    /// For tests: models that are already loaded.
    init(
        run: RunSummary, now: Date, showsPanel: Bool, timeline: RunTimelineModel?,
        network: RunNetworkModel?, feed: EventFeed?, loader: (any EventBlobLoading)? = nil,
        openDetail: Int? = nil, detailStates: [BlobSlot: BlobState] = [:],
        settings: SessionSettingsModel? = nil
    ) {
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
                    .frame(width: RunsLayout.sideColumnWidth)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onAppear { feed?.show(runActive: runActive) }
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
                    PillTab(id: $0, title: $0.rawValue, symbol: symbol(for: $0))
                },
                selection: $tab)
            switch tab {
            case .timeline:
                if let timeline {
                    RunTimelineTab(
                        model: timeline, runActive: runActive, events: feed?.events ?? [],
                        onOpen: { detailId = $0 })
                } else {
                    RunTabPlaceholder()
                }
            case .network:
                if let network {
                    RunNetworkTab(model: network, runActive: runActive, onOpen: { detailId = $0 })
                } else {
                    RunTabPlaceholder()
                }
            }
        }
        .padding(.horizontal, Tokens.Spacing.l)
    }

    private func symbol(for tab: TraceTab) -> String {
        Tokens.Icons.runTabs.first { $0.item == tab.rawValue }?.symbol ?? "circle"
    }

    // MARK: The session panel

    private var use: SessionUse { SessionUse(events: feed?.events ?? []) }

    private var panel: some View {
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

    private struct SettingsKey: Hashable {
        let count: Int
        let active: Bool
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

/// The sizes of the three columns of trace mode.
enum RunsLayout {
    static let sideColumnWidth: CGFloat = 260
    /// Under this page width the right panel hides itself.
    static let panelMinimumPageWidth: CGFloat = 900

    static func showsPanel(pageWidth: CGFloat, hidden: Bool) -> Bool {
        !hidden && pageWidth >= panelMinimumPageWidth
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
