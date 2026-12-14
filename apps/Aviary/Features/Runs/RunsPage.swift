import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The session page (ruling E67): the run list column, with search and filters at its top, the
/// open run's page, and the right panel (ruling H1). The run list and the right panel open and
/// close from the window's top row; both start at the same height. The newest run is open when
/// none is selected. New Run (group N) opens the New Run sheet; a run also starts in a terminal.
struct RunsPage: View {
    @Bindable var model: AppModel
    /// The clock for the row times. Tests pass a fixed one.
    private let now: () -> Date
    /// The daemon's event calls; nil takes the model's client when it has them.
    private let eventsClientOverride: (any EventsClient)?
    /// Tests give a trace page whose models are already loaded.
    private let traceBuilder: ((RunSummary) -> RunTracePage)?
    @State private var stopping: RunSummary?
    @State private var traceTab: TraceTab = .terminal
    /// Whether the run list column shows (ruling H1). Hiding it keeps the open run.
    @Binding var runListShown: Bool
    /// Whether the right panel column shows (ruling H1).
    @Binding var rightPanelShown: Bool
    /// What the right panel shows: the open run's page puts its session panel here.
    @State private var rightPanel = RightPanelSlot()
    /// The side that stays when the row is too narrow for both (task G-6): the one opened last.
    @State private var narrowKeeps: ShellSide = .trailing
    /// Whether the row is wide enough for the run list, the run and the right panel.
    @State private var fitsBothSides = true

    init(
        model: AppModel, now: @escaping () -> Date = { Date() },
        startsInTab: TraceTab = .terminal,
        eventsClient: (any EventsClient)? = nil,
        runListShown: Binding<Bool> = .constant(true),
        rightPanelShown: Binding<Bool> = .constant(true),
        traceBuilder: ((RunSummary) -> RunTracePage)? = nil
    ) {
        self.model = model
        self._runListShown = runListShown
        self._rightPanelShown = rightPanelShown
        self.now = now
        self.eventsClientOverride = eventsClient
        self.traceBuilder = traceBuilder
        self._traceTab = State(initialValue: startsInTab)
    }

    private var eventsClient: (any EventsClient)? {
        eventsClientOverride ?? (model.changesClient as? any EventsClient)
    }

    /// The open run: the selected one, else the newest the list shows.
    private var openRun: RunSummary? { model.selectedRun ?? model.visibleRuns.first }

    /// The list row of the open run: the newest run of its chain of resumes (amendment C60),
    /// so an older run opened from the run page keeps its chain's row selected.
    private var openRowID: String? {
        guard let run = openRun else { return nil }
        return model.chain(of: run.id)?.newest.id ?? run.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            GeometryReader { geometry in
                columns(width: geometry.size.width)
                    .onChange(of: geometry.size.width >= RunsLayout.bothSidesWidth, initial: true) {
                        _, fits in
                        fitsBothSides = fits
                        closeHiddenSide()
                    }
            }
        }
        .environment(rightPanel)
        .padding(Tokens.Spacing.contentPadding)
        .toast(model.actionError)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: runListShown) { _, shown in
            if shown { narrowKeeps = .runList }
            closeHiddenSide()
        }
        .onChange(of: rightPanelShown) { _, shown in
            if shown { narrowKeeps = .trailing }
            closeHiddenSide()
        }
        // Asks the daemon about the change sets of ended runs when the list changes (test UX-4).
        .task(id: model.runs) { await model.changes.refresh(runs: model.runs) }
        // A run that ended closes its shell terminals (ruling J3).
        .onChange(of: model.runs) { model.shells.sync(runs: model.runs) }
        .sheet(isPresented: $model.newRunShown, onDismiss: { model.clearNewRunError() }) {
            NewRunSheet(
                agents: Self.newRunAgents, errorText: model.newRunError,
                busy: model.isStartingNewRun,
                onStart: { startNewRun($0) }, onCancel: { model.newRunShown = false })
        }
        .alert(
            "Stop this run?", isPresented: stopAlertShown, presenting: stopping
        ) { run in
            Button("Stop", role: .destructive) { Task { await model.stop(run: run.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(AppModel.stopConfirmation)
        }
    }

    /// Task G-6: in a row too narrow for both columns the side opened last stays and the other
    /// closes, so its toggle shows what the page shows.
    private func closeHiddenSide() {
        let shown = RunsLayout.shownSides(
            width: fitsBothSides ? .infinity : 0, list: runListShown, panel: rightPanelShown,
            keep: narrowKeeps)
        if shown.list != runListShown { runListShown = shown.list }
        if shown.panel != rightPanelShown { rightPanelShown = shown.panel }
    }

    /// The run list, the open run and the right panel, in a row of the given width.
    private func columns(width: CGFloat) -> some View {
        let shown = RunsLayout.shownSides(
            width: width, list: runListShown, panel: rightPanelShown, keep: narrowKeeps)
        return HStack(alignment: .top, spacing: 0) {
            if shown.list {
                // Task G-6: narrowed when the run would get less than its least width.
                listColumn
                    .frame(width: RunsLayout.listWidth(row: width, panel: shown.panel))
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                columnSeparator
            }
            // Task G-3: the run takes what the columns leave, never more; its tabs scroll or
            // wrap inside it, so a long value cannot push it under the right panel.
            runArea
                .padding(.leading, shown.list ? Tokens.Spacing.l : 0)
                .frame(
                    minWidth: 0, maxWidth: .infinity, maxHeight: .infinity,
                    alignment: .topLeading
                )
                .clipped()
            if shown.panel {
                columnSeparator
                // The panel's content pads itself.
                ShellRightPanel(slot: rightPanel)
                    .shellPanelWidth(.trailing)
                    // Owner's test, 6 December 2026: the panel's right margin is as small as its
                    // left one, so it reaches into the page's 24 pt and keeps 12 pt of it.
                    .padding(.trailing, Tokens.Spacing.m - Tokens.Spacing.contentPadding)
            }
        }
    }

    private var listColumn: some View {
        // Grouped once per render, not once per row.
        let counts = Dictionary(
            RunChains.group(model.runs).map { ($0.newest.id, $0.count) },
            uniquingKeysWith: { first, _ in first })
        return RunListColumn(
            runs: model.visibleRuns, openID: openRowID, now: now(),
            searchText: $model.searchText, filter: $model.filter,
            emptyMessage: model.runs.isEmpty ? nil : "No runs match the filter or the search.",
            chip: { model.changes.chip(for: $0) }, duration: { model.duration(of: $0) },
            onSelect: { open($0) }, onReview: { showChanges($0) },
            onStop: { stopping = $0 },
            onRename: { run, name in Task { await model.rename(run.id, to: name) } },
            onPin: { run, pinned in Task { await model.setPinned(run.id, pinned) } },
            onDelete: { run in Task { await model.delete(run: run.id) } },
            diskUse: { await model.diskUse(of: $0.id) },
            chainCount: { counts[$0.id] ?? 1 },
            onNewRun: { model.newRunShown = true }
        )
    }

    private var columnSeparator: some View {
        Rectangle().fill(Color.av.separator).frame(width: 1)
            .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var runArea: some View {
        if let run = openRun {
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                traceHeader(run)
                traceContent(run)
            }
        } else {
            EmptyState(message: emptyMessage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The run's title in the page title style and its state as a chip. The run's actions
    /// (Play, Stop, Pause) are pills in the Terminal card's top bar; Stop and Review are also
    /// pills in the list's disclosure.
    private func traceHeader(_ run: RunSummary) -> some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            Text(RunListColumn.name(run, plain: true))
                .avStyle("pageTitle")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            let state = AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
            StatusPill(state: state, agent: RunsRowMapper.agentColor(run.agentId))
            if let chain = model.chain(of: run.id), chain.count > 1 {
                chainMenu(chain, open: run)
            }
            Spacer(minLength: Tokens.Spacing.m)
        }
    }

    /// The runs of the open run's chain of resumes (amendment C60), newest first: the list
    /// shows only the newest, so the older ones are reached here. Picking one opens it.
    private func chainMenu(_ chain: RunChain, open run: RunSummary) -> some View {
        let position = chain.count - (chain.runs.firstIndex { $0.id == run.id } ?? 0)
        return Menu {
            ForEach(Array(chain.runs.enumerated()), id: \.element.id) { offset, member in
                Button(Self.chainItemTitle(member, number: chain.count - offset, now: now())) {
                    open(member)
                }
                .disabled(member.id == run.id)
            }
        } label: {
            Text("Run \(position) of \(chain.count)")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("This session was resumed. Open an earlier run of it.")
        .accessibilityLabel("Run \(position) of \(chain.count) of this session. Open another run.")
    }

    /// One run of the chain menu: its number in the chain, then its state and time.
    static func chainItemTitle(_ run: RunSummary, number: Int, now: Date) -> String {
        let row = RunsRowMapper.model(run, now: now)
        let state = RunRowText.subtitle(
            state: row.state, elapsed: row.elapsed, endedAgo: row.endedAgo)
        return "Run \(number): \(state)"
    }

    /// The session panel goes to the page's right panel column (ruling H1), not into the trace.
    private func traceContent(_ run: RunSummary) -> some View {
        Group {
            if let traceBuilder {
                traceBuilder(run)
            } else {
                RunTracePage(
                    run: run, client: eventsClient, now: now(), showsPanel: false,
                    tab: $traceTab, changesToReview: model.changes.chip(for: run).toReview,
                    changesClient: model.changesClient,
                    onChangesDecision: { [changes = model.changes] in changes.invalidate(run.id)
                    },
                    loader: model.changesClient as? any EventBlobLoading,
                    policyClient: model.changesClient as? any RunPolicyClient,
                    onResume: { resume(run) },
                    onDelete: { [model] in Task { await model.delete(run: run.id) } },
                    shells: model.shells)
            }
        }
        .id(run.id)
    }

    private func open(_ run: RunSummary) {
        model.selectedRunID = run.id
        traceTab = .terminal
    }

    /// Play on an ended run (ruling E81): the new run opens on its Terminal tab. A refusal
    /// shows above the list.
    private func resume(_ run: RunSummary) {
        Task {
            if await model.resume(run: run.id) != nil { traceTab = .terminal }
        }
    }

    /// The agents the New Run sheet offers, from the bundled definitions.
    static let newRunAgents = NewRunAgent.builtIn()

    /// Start in the New Run sheet (group N): the new run opens on its Terminal tab. A refusal
    /// shows in the sheet, which stays open.
    private func startNewRun(_ choice: NewRunChoice) {
        Task {
            if await model.startNewRun(choice) != nil { traceTab = .terminal }
        }
    }

    /// The run's changes are a tab of its own page (ruling E38).
    private func showChanges(_ run: RunSummary) {
        model.selectedRunID = run.id
        traceTab = .changes
    }

    private var stopAlertShown: Binding<Bool> {
        Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } })
    }

    /// Spec 5.22: "No runs yet. Open Terminal, go to a project folder and run claude." The
    /// command words come from the bundled agent definitions (premium plan F6b), so with Codex
    /// it reads "run claude or codex". While the daemon is away the shell's `ServiceNotice`
    /// says so; the page keeps its normal empty state.
    private var emptyMessage: Text {
        let mono = Font.av(Tokens.textStyle("mono"))
        let commands = RunsRowMapper.agentCommands
        var text = Text("No runs yet. Open Terminal, go to a project folder and run ")
        for (index, command) in commands.enumerated() {
            if index > 0 {
                text = text + Text(index == commands.count - 1 ? " or " : ", ")
            }
            text = text + Text(command).font(mono)
        }
        return text + Text(".")
    }

}

/// One row of the runs list (ruling E38): no button of any kind. A click opens the run; the
/// actions (Stop, the changes) are in the run's own page.
struct RunListRow: View {
    let run: RunSummary
    let now: Date
    let chip: RunChangeChip
    let selected: Bool
    let onOpen: () -> Void

    var body: some View {
        // The row's own menu lists actions the preview does not have, so it is hidden.
        RunRow(
            RunsRowMapper.model(run, now: now, chip: chip), selected: selected, showsMenu: false,
            showsChange: true
        )
        .contentShape(Rectangle())
        // One click opens the run in trace mode (ruling E18).
        .onTapGesture(perform: onOpen)
        .accessibilityAction(named: "Open", onOpen)
    }
}

/// Turns a `RunSummary` into what `RunRow` shows.
enum RunsRowMapper {
    /// The change chip of the design system for a daemon chip. The run state and the change
    /// status stay apart (test UX-4): a pending change and a direct write differ in symbol
    /// and in text.
    static func changeStatus(_ chip: RunChangeChip) -> AviaryDesignSystem.ChangeStatus {
        AviaryDesignSystem.ChangeStatus(rawValue: chip.status.rawValue) ?? .none
    }

    /// Whether the run has a change set the window can show.
    static func hasChanges(_ chip: RunChangeChip) -> Bool { chip.status != .none }

    static func model(_ run: RunSummary, now: Date, chip: RunChangeChip = .none) -> RunRowModel {
        let state = AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
        let started = run.startedAt.map(Formatting.date(from:))
        let ended = run.endedAt.map(Formatting.date(from:))
        return RunRowModel(
            id: run.id, agentName: agentName(run.agentId), agentColor: agentColor(run.agentId),
            projectName: run.projectId, state: state,
            elapsed: started.map { now.timeIntervalSince($0) },
            endedAgo: ended.map { now.timeIntervalSince($0) },
            change: changeStatus(chip), toReview: chip.toReview, applied: chip.applied)
    }

    /// The agents of the definitions bundled with the app (premium plan F6b). A name comes
    /// from here first.
    static let catalog = SetupModel.builtInAgents()

    /// The `command` of each bundled definition, in file order: the words the empty list asks
    /// the person to run. `claude` when the folder holds none.
    static let agentCommands = commands(
        definitionsIn: Bundle.main.resourceURL?.appendingPathComponent("agents"))

    static func commands(definitionsIn folder: URL?) -> [String] {
        let files =
            folder.flatMap {
                try? FileManager.default.contentsOfDirectory(
                    at: $0, includingPropertiesForKeys: nil)
            } ?? []
        let found =
            files
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { file -> String? in
                guard let data = try? Data(contentsOf: file),
                    let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                    let command = top["command"] as? String, !command.isEmpty
                else { return nil }
                return command
            }
        return found.isEmpty ? ["claude"] : found
    }

    static func agentName(_ id: String) -> String { agentName(id, catalog: catalog) }

    /// The catalog's name of the agent; else the three agents the spec spells out (4.3); any
    /// other id is shown as it is.
    static func agentName(_ id: String, catalog: [SetupAgent]) -> String {
        if let agent = catalog.first(where: { $0.id == id }) { return agent.title }
        return switch id {
        case "claude-code": "Claude Code"
        case "codex": "Codex"
        case "droid": "Droid"
        default: id
        }
    }

    static func agentColor(_ id: String) -> Color {
        switch id {
        case "codex": Color.av.agentCodex
        case "droid": Color.av.agentDroid
        default: Color.av.agentClaudeCode
        }
    }
}

/// The few things the page does with the file system and the pasteboard.
enum RunsFolder {
    static func exists(_ path: String?) -> Bool {
        guard let path else { return false }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
            && isFolder.boolValue
    }

    static func reveal(_ path: String?) {
        guard exists(path), let path else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension RunsRowMapper {
    /// The chip text of spec 4.3, as the Info rows and the tests read it.
    static func changeText(_ chip: RunChangeChip) -> String {
        changeStatus(chip).chipText(toReview: chip.toReview, applied: chip.applied)
    }
}
