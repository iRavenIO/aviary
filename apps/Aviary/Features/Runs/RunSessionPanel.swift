import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The session panel of a run: the top block (model, context meter, effort; ruling G11), the
/// tokens, the numbers and the settings. It reads the page's shared feed, so it stays live
/// wherever it is drawn.
struct RunSessionPanel: View {
    let run: RunSummary
    let now: Date
    let feed: EventFeed?
    let settings: SessionSettingsModel?
    /// Loads the whole text of the events a background task's window shows; nil shows only what
    /// the events hold.
    var loader: (any EventBlobLoading)? = nil
    /// The titles of the Session settings groups open at first; every group is closed by
    /// default.
    var openGroups: Set<String> = []
    /// The run's settings, for the context size ladder of the top block.
    var runSettings: RunSettingsModel? = nil

    /// The Mac's name for the Environment card; a test passes its own.
    var machineName: String? = Host.current().localizedName
    /// The branch of the run's folder, read once per folder off the main thread.
    @State private var gitHead: GitHead?
    /// The branch shown before the folder is read; a render passes one.
    var seedHead: GitHead? = nil

    private var use: SessionUse { SessionUse(events: feed?.events ?? []) }

    /// Where the run works (owner's request, 6 December 2026): the Mac and the VM profile, the
    /// folder and its branch.
    private var environmentPart: some View {
        EnvironmentCard(
            title: RunEnvironmentText.title,
            rows: RunEnvironmentText.lines(
                run: run, machine: machineName, head: gitHead ?? seedHead
            ).map {
                EnvironmentCardRow(key: $0.key, value: $0.value, detail: $0.detail, help: $0.help)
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
            VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
                environmentPart
                SessionTopBlock(
                    settings: settings, meter: meter, reportedModel: use.model,
                    autoPick: ModelAutoPickNote(events: feed?.events ?? []),
                    runSettings: runSettings,
                    usedEffort: ContextSeries(events: feed?.events ?? []).newestMainEvent
                        .flatMap { EventRows.textAttr($0, "effort") },
                    usedWindow: ContextSeries(events: feed?.events ?? []).newestMain?.window)
                subagentsPart
                contextPart(use)
                tokensPart(use)
                group(
                    "Agent", rows: use.agentLines.map(Self.row),
                    note: use.hasAgentNumbers ? nil : SessionText.laterVersion)
                group("Host", rows: use.hostLines(duration: durationText).map(Self.row), note: nil)
                settingsPart
            }
            // Even margins on both sides (owner's test, 6 December 2026): 12 pt after the
            // separator at the left, 12 pt of the page's margin at the right (RunsPage).
            .padding(.leading, Tokens.Spacing.m)
            .padding(.bottom, Tokens.Spacing.l)
        }
        .accessibilityLabel("Session")
        // A failed change rises from the bottom (owner's request, 6 December 2026); a failed
        // first read stays in place of the settings.
        .toast(
            settings?.policy == nil ? nil : settings?.errorText, token: settings?.failures ?? 0)
    }

    /// The subagents the run started, live (owner's request, 6 December 2026). A subagent
    /// keeps the session's effort; its model is the one its call or its requests name.
    @ViewBuilder private var subagentsPart: some View {
        let rows = SubagentList.rows(events: feed?.events ?? [])
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text("Subagents")
                    .font(Font.av(Tokens.textStyle("section")))
                    .foregroundStyle(Color.av.textTertiary)
                    .textCase(.uppercase)
                    .accessibilityAddTraits(.isHeader)
                ForEach(rows) { row in
                    SubagentPanelRow(
                        name: row.name, detail: row.detail, isRunning: row.isRunning,
                        effort: subagentEffort, model: row.model)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var subagentEffort: SessionTopEffort? {
        guard let policy = settings?.policy, let levels = policy.agentEffortLevels else {
            return nil
        }
        if policy.agentModel == SessionSettingsText.autoModelId {
            return SessionTopEffort(
                level: nil, count: levels.count, word: SessionSettingsText.autoEffortWord)
        }
        return SessionTopEffort(
            level: SessionSettingsText.effortIndex(policy.agentEffort, levels: levels),
            count: levels.count, word: SessionSettingsText.agentValue(policy.agentEffort))
    }

    /// The Tokens group (ruling G1): the sums of every model call, then one line per model when
    /// the run used more than one.
    private func tokensPart(_ use: SessionUse) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("Tokens")
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            // The bar's legend holds the same numbers, so the table shows only without it.
            if let split = use.tokenSplit {
                TokenUseBar(
                    session: split, turns: use.turnTokens, cost: use.priceCost,
                    costMissing: use.priceCostMissing)
            } else {
                KeyValueTable(rows: use.tokenLines.map(Self.row))
            }
            let models = use.modelTokenLines
            if !models.isEmpty {
                KeyValueTable(rows: models.map(Self.row))
                    .accessibilityLabel("Tokens by model")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// The context meter of the top block. It follows the newest main request against the full
    /// mark, as the Context tab's Now part does (`ContextSeries`; CTX-0 result of the context
    /// plan): a subagent's request no longer moves it, and the full mark is where the agent
    /// compacts when the run knows it.
    private var meter: ContextMeter {
        let series = ContextSeries(events: feed?.events ?? [])
        return ContextMeter(
            fraction: series.fraction, detail: meterDetail(series),
            percent: series.fraction.map(SessionText.percent))
    }

    /// Under the top block: the fixed overhead (ruling X3) and the split by kind when the newest
    /// event carried one (ruling H5). The split follows the newest main request too, so a
    /// subagent's request does not change it.
    @ViewBuilder private func contextPart(_ use: SessionUse) -> some View {
        let series = ContextSeries(events: feed?.events ?? [])
        let newest = series.newestMainEvent.map { SessionUse(events: [$0]) } ?? use
        let split = newest.contextSplit
        let overhead = series.parts?.overhead
        if overhead != nil || !split.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if let overhead { ContextOverheadLine(overhead: overhead) }
                if !split.isEmpty { ContextSplitView(rows: split, free: newest.contextFree) }
            }
        }
    }

    /// Only the tokens in use: the size is the Context size box under it (owner's request,
    /// 6 December 2026), so the meter does not name a second size beside it.
    private func meterDetail(_ series: ContextSeries) -> String? {
        series.tokens.map(SessionText.tokens)
    }

    /// A group of key and value rows, drawn as `SessionPanel` draws its Agent and Host groups
    /// (copied from that component, where it is private). The key keeps its one line; the value
    /// takes the rest of the column and is cut in the middle.
    private func group(_ title: String, rows: [KeyValueRow], note: String?) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(title)
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: Tokens.Spacing.xs) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                        Text(row.key)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textSecondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        Spacer(minLength: Tokens.Spacing.s)
                        Text(verbatim: row.value)
                            .font(Font.av(Tokens.textStyle("body")))
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.value)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if let note {
                Text(note)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
                    .padding(.top, Tokens.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private static func row(_ line: SessionLine) -> KeyValueRow {
        KeyValueRow(key: line.key, value: line.value)
    }

    /// The Session settings list. Its first group is the run's Background tasks (the owner's
    /// word), shown even when the panel has no settings.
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
