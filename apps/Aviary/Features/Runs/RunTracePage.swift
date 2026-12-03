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
/// session panel. The panel is a pure function of the run's events (`SessionUse`).
struct RunTracePage: View {
    let run: RunSummary
    let now: Date
    let showsPanel: Bool
    @State private var tab: TraceTab = .timeline
    @State private var timeline: RunTimelineModel?
    @State private var network: RunNetworkModel?
    /// The session panel's own feed, for the kinds it reads. The two tabs poll their own
    /// feeds; sharing one needs a change in Core.
    @State private var feed: EventFeed?

    init(run: RunSummary, client: (any EventsClient)?, now: Date, showsPanel: Bool) {
        let active = Formatting.isActive(run.state)
        self.init(
            run: run, now: now, showsPanel: showsPanel,
            timeline: client.map {
                RunTimelineModel(client: $0, runId: run.id, runActive: active)
            },
            network: client.map {
                RunNetworkModel(client: $0, runId: run.id, runActive: active)
            },
            feed: client.map {
                EventFeed(
                    client: $0, runId: run.id,
                    kinds: [.net, .blocked, .context, .user, .tool])
            })
    }

    /// For tests: models that are already loaded.
    init(
        run: RunSummary, now: Date, showsPanel: Bool, timeline: RunTimelineModel?,
        network: RunNetworkModel?, feed: EventFeed?
    ) {
        self.run = run
        self.now = now
        self.showsPanel = showsPanel
        self._timeline = State(initialValue: timeline)
        self._network = State(initialValue: network)
        self._feed = State(initialValue: feed)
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
        .onDisappear { feed?.hide() }
        .onChange(of: runActive) { feed?.show(runActive: runActive) }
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
                    RunTimelineTab(model: timeline, runActive: runActive)
                } else {
                    RunTabPlaceholder()
                }
            case .network:
                if let network {
                    RunNetworkTab(model: network, runActive: runActive)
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
            SessionPanel(
                meter: ContextMeter(
                    fraction: use.contextFraction, detail: meterDetail(use),
                    percent: use.contextFraction.map(SessionText.percent)),
                agentRows: use.agentLines.map(Self.row),
                hostRows: use.hostLines(duration: durationText).map(Self.row),
                agentNote: use.hasAgentNumbers ? nil : SessionText.laterVersion
            )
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
