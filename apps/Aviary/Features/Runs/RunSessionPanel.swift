import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The session panel of a run: the environment, the context split, the tokens, the numbers
/// and the settings. The groups stand on the ground in one column, with no card. It reads the
/// page's shared feed, so it stays live wherever it is drawn.
struct RunSessionPanel: View {
    let run: RunSummary
    let now: Date
    let feed: EventFeed?
    let settings: SessionSettingsModel?
    /// "Keep running"; nil draws none.
    var keepRunning: KeepRunningModel? = nil
    /// Loads the whole text of the events a background task's window shows; nil shows only what
    /// the events hold.
    var loader: (any EventBlobLoading)? = nil
    /// The titles of the Session settings groups open at first; every group is closed by
    /// default.
    var openGroups: Set<String> = []

    /// The Mac's name for the help of the Machine row; a test passes its own.
    var machineName: String? = Host.current().localizedName
    /// The branch of the run's folder, read once per folder off the main thread.
    @State private var gitHead: GitHead?
    /// The branch shown before the folder is read; a render passes one.
    var seedHead: GitHead? = nil

    /// The first read of the events is not back yet, so nothing is known about them.
    private var eventsLoading: Bool {
        feed.map { !$0.hasLoaded && $0.errorText == nil } ?? false
    }

    private var networkLoading: Bool {
        settings.map { $0.policy == nil && $0.errorText == nil } ?? false
    }

    private var use: SessionUse { SessionUse(events: feed?.events ?? []) }

    /// Where the run works: the Mac and the VM profile, the
    /// folder and its branch.
    private var environmentPart: some View {
        EnvironmentGroup(
            title: RunEnvironmentText.title,
            rows: RunEnvironmentText.lines(
                run: run, machine: machineName, head: gitHead ?? seedHead,
                network: settings?.policy?.networkMode, networkLoading: networkLoading,
                model: use.model,
                effort: ContextSeries(events: feed?.events ?? []).newestMainEvent
                    .flatMap { EventRows.textAttr($0, "effort") }
            ).map {
                EnvironmentRow(
                    key: $0.key, value: $0.value, detail: $0.detail, help: $0.help,
                    isKnown: $0.isKnown, isLoading: $0.isLoading)
            }
        )
        .task(id: run.cwd) {
            let folder = run.cwd
            gitHead = await Task.detached { GitHeadReader.head(of: folder) }.value
        }
    }

    var body: some View {
        let use = use
        return AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
                environmentPart
                if let keepRunning { KeepRunningGroup(model: keepRunning) }
                subagentsPart
                contextPart(use)
                tokensPart(use)
                group(
                    "Agent", lines: use.agentLines,
                    note: use.hasAgentNumbers || eventsLoading ? nil : SessionText.laterVersion,
                    loading: eventsLoading)
                group("Host", lines: use.hostLines(duration: durationText, loading: eventsLoading))
                settingsPart
            }
            // Even margins on both sides: 12 pt after the
            // separator at the left, 12 pt of the page's margin at the right (RunsPage).
            .padding(.leading, Tokens.Spacing.m)
            .padding(.bottom, Tokens.Spacing.l)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Session")
        // A failed change rises from the bottom; a failed
        // first read stays in place of the settings.
        .toast(
            settings?.policy == nil ? nil : settings?.errorText, token: settings?.failures ?? 0)
    }

    /// The subagents the run started, live. A subagent
    /// keeps the session's effort; its model is the one its call or its requests name.
    @ViewBuilder private var subagentsPart: some View {
        let rows = SubagentList.rows(
            events: feed?.events ?? [],
            runActive: Formatting.isActive(feed?.runState ?? run.state))
        if !rows.isEmpty {
            section("Subagents") {
                ForEach(rows) { row in
                    SubagentPanelRow(
                        name: row.name, detail: row.detail, state: row.stateWord,
                        symbol: BackgroundTasksSection.symbol(row.state),
                        tint: BackgroundTasksSection.color(row.state),
                        effort: nil, model: row.model)
                }
            }
        }
    }

    /// The Tokens group: the sums of every model call, then one line per model when
    /// the run used more than one.
    private func tokensPart(_ use: SessionUse) -> some View {
        section("Tokens") {
            // The bar's legend holds the same numbers, so the rows show only without it.
            if let split = use.tokenSplit {
                TokenUseBar(
                    session: split, turns: use.turnTokens, cost: use.priceCost,
                    costMissing: use.priceCostMissing)
            } else if eventsLoading {
                LoadingMark()
            } else if use.tokenLines.isEmpty {
                quiet(SessionText.noTokens)
            } else {
                rows(use.tokenLines)
            }
            let models = use.modelTokenLines
            if !models.isEmpty {
                Text("By model")
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .padding(.top, Tokens.Spacing.s)
                rows(models)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Tokens by model")
            }
        }
    }

    /// The use of the model's window, the split by kind when the newest event carried one
    /// and the fixed overhead. All follow the newest main request, so a
    /// subagent's request does not change them.
    @ViewBuilder private func contextPart(_ use: SessionUse) -> some View {
        let series = ContextSeries(events: feed?.events ?? [])
        let newest = series.newestMainEvent.map { SessionUse(events: [$0]) } ?? use
        let split = newest.contextSplit
        let overhead = series.parts?.overhead
        let percent = newest.contextFraction.map(SessionText.percent)
        if overhead != nil || !split.isEmpty || percent != nil {
            section("Context") {
                if !split.isEmpty {
                    ContextSplitView(
                        rows: split, free: newest.contextFree, inUse: percent,
                        detail: Self.contextDetail(newest))
                } else if percent != nil {
                    ContextMeter(
                        fraction: newest.contextFraction, detail: Self.contextDetail(newest),
                        percent: percent)
                }
                if let overhead { ContextOverheadLine(overhead: overhead) }
            }
        }
    }

    /// "48K of 200K tokens"; nil while a number is missing.
    private static func contextDetail(_ use: SessionUse) -> String? {
        guard let tokens = use.contextTokens, let window = use.contextWindow else { return nil }
        return ContextTabText.detail(tokens: tokens, of: window)
    }

    /// A part of the panel: its name, then what it holds.
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            PanelGroupTitle(title)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func group(
        _ title: String, lines: [SessionLine], note: String? = nil, loading: Bool = false
    )
        -> some View
    {
        section(title) {
            if !lines.isEmpty { rows(lines) } else if loading { LoadingMark() }
            if let note { quiet(note) }
        }
    }

    /// The one line of a group that has nothing to list yet.
    private func quiet(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("body")
            .foregroundStyle(Color.av.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func rows(_ lines: [SessionLine]) -> some View {
        VStack(spacing: Tokens.Spacing.s) {
            ForEach(lines, id: \.key) {
                PanelValueRow(
                    key: $0.key, value: $0.value, isKnown: $0.isKnown, isLoading: $0.isLoading)
            }
        }
    }

    /// The Session settings list. Its first group is the run's Background tasks,
    /// shown even when the panel has no settings.
    @ViewBuilder private var settingsPart: some View {
        let tasks = BackgroundTasksSection.group(
            runId: feed?.runId ?? run.id, events: feed?.events ?? [],
            runActive: Formatting.isActive(feed?.runState ?? run.state), loader: loader)
        if let settings {
            SessionSettingsView(model: settings, openGroups: openGroups, leadingGroup: tasks)
        } else {
            TasksOnlySettings(group: tasks, openGroups: openGroups)
        }
    }

    private var durationText: String? {
        guard let start = run.startedAt else { return nil }
        let end = run.endedAt.map(Formatting.date(from:)) ?? now
        return SessionText.duration(end.timeIntervalSince(Formatting.date(from: start)))
    }
}

/// The Session settings part when the panel has no settings: only the Background tasks group.
private struct TasksOnlySettings: View {
    let group: SettingsLeadingGroup
    @State private var openGroups: Set<String>

    init(group: SettingsLeadingGroup, openGroups: Set<String>) {
        self.group = group
        self._openGroups = State(initialValue: openGroups)
    }

    var body: some View {
        SessionSettingsPanel(
            rows: [], rules: [], canChange: false, hostInput: .constant(""),
            leadingGroup: group, openGroups: $openGroups)
    }
}
