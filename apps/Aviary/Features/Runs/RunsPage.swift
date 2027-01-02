import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The session page: the run list column, with search and filters at its top, the
/// open run's page, and the right panel. The run list and the right panel open and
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
    /// Whether the run list column shows. Hiding it keeps the open run.
    @Binding var runListShown: Bool
    /// Whether the right panel column shows.
    @Binding var rightPanelShown: Bool
    /// Whether the right panel is open over the page, in a window too narrow for its column.
    private let rightPanelOver: Bool
    private let onCloseOver: () -> Void
    /// Opens or closes the run list, by its key; nil where the window has no such choice.
    private let onToggleRunList: (() -> Void)?
    /// Opens the page Images; nil where the window has no such page.
    private let onOpenImages: (() -> Void)?
    /// What the right panel shows, in its column and over the page: the open run's page puts its
    /// session panel here.
    @State private var rightPanel = RightPanelSlot()
    /// The side that stays when the row is too narrow for both: the one opened last.
    @State private var narrowKeeps: ShellSide = .trailing
    /// Whether the row is wide enough for the run list, the run and the right panel.
    @State private var fitsBothSides = true

    init(
        model: AppModel, now: @escaping () -> Date = { Date() },
        startsInTab: TraceTab = .terminal,
        eventsClient: (any EventsClient)? = nil,
        runListShown: Binding<Bool> = .constant(true),
        rightPanelShown: Binding<Bool> = .constant(true),
        rightPanelOver: Bool = false, onCloseOver: @escaping () -> Void = {},
        onToggleRunList: (() -> Void)? = nil,
        onOpenImages: (() -> Void)? = nil,
        traceBuilder: ((RunSummary) -> RunTracePage)? = nil
    ) {
        self.model = model
        self._runListShown = runListShown
        self._rightPanelShown = rightPanelShown
        self.rightPanelOver = rightPanelOver
        self.onCloseOver = onCloseOver
        self.onToggleRunList = onToggleRunList
        self.onOpenImages = onOpenImages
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

    /// The list row of the open run: the newest run of its chain of resumes,
    /// so an older run opened from the run page keeps its chain's row selected.
    private var openRowID: String? {
        guard let run = openRun else { return nil }
        return model.chain(of: run.id)?.newest.id ?? run.id
    }

    var body: some View {
        GeometryReader { geometry in
            columns(width: geometry.size.width)
                .onChange(of: geometry.size.width >= RunsLayout.bothSidesWidth, initial: true) {
                    _, fits in
                    fitsBothSides = fits
                    closeHiddenSide()
                }
        }
        .environment(rightPanel)
        .padding(Tokens.Spacing.contentPadding)
        .toast(model.actionError)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .trailing) {
            if rightPanelOver {
                ShellRightPanelOver(slot: rightPanel, onClose: onCloseOver)
                    .transition(.move(edge: .trailing))
            }
        }
        .background { runListKey }
        .onChange(of: runListShown) { _, shown in
            if shown { narrowKeeps = .runList }
            closeHiddenSide()
        }
        .onChange(of: rightPanelShown) { _, shown in
            if shown { narrowKeeps = .trailing }
            closeHiddenSide()
        }
        // Asks the daemon about the change sets of ended runs when the list changes.
        .task(id: model.runs) { await model.changes.refresh(runs: model.runs) }
        // A run that ended closes its shell terminals.
        .onChange(of: model.runs) { model.shells.sync(runs: model.runs) }
        // The stop question closes when its run has ended by other means.
        .onChange(of: model.runs) {
            if let run = stopping, !Formatting.canStop(run.id, in: model.runs) { stopping = nil }
        }
        .sheet(isPresented: $model.newRunShown, onDismiss: { model.clearNewRunError() }) {
            NewRunSheet(
                agents: NewRunAgent.offered(Self.newRunAgents, under: model.agentLists),
                errorText: model.newRunError,
                busy: model.isStartingNewRun,
                onStart: { startNewRun($0) }, onCancel: { model.newRunShown = false },
                signInNeeded: model.account?.needsSignInForRuns == true,
                onOpenAccount: {
                    model.newRunShown = false
                    model.account?.showsAccount = true
                },
                sshNotice: { folder in
                    await SSHKeyModel.notice(
                        folder: folder, client: model.changesClient as? any SSHKeyClient)
                },
                places: model.places,
                signInNote: { await model.signInNote(agentId: $0) })
        }
        .task(id: model.newRunShown) { if model.newRunShown { await model.refreshAgentLists() } }
        .alert(
            stopping.map { RunListColumn.stopTitle(RunListColumn.name($0)) } ?? "",
            isPresented: stopAlertShown, presenting: stopping
        ) { run in
            Button("Stop run", role: .destructive) { Task { await model.stop(run: run.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(AppModel.stopConfirmation)
        }
    }

    /// In a row too narrow for both columns the side opened last stays and the other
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
                // Narrowed when the run would get less than its least width.
                listColumn
                    .frame(width: RunsLayout.listWidth(row: width, panel: shown.panel))
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                columnSeparator
            }
            // The run takes what the columns leave, never more, so a long value cannot
            // push it under the right panel.
            runArea
                .padding(.leading, shown.list ? Tokens.Spacing.l : 0)
                .padding(.trailing, shown.panel ? Tokens.Spacing.l : 0)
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
                    // The panel's right margin is as small as its
                    // left one, so it reaches into the page's 24 pt and keeps 12 pt of it.
                    .padding(.trailing, Tokens.Spacing.m - Tokens.Spacing.contentPadding)
            }
        }
    }

    private var listColumn: some View {
        // Grouped once per render, not once per row.
        let chains = Dictionary(
            RunChains.group(model.runs).map { ($0.newest.id, $0.runs) },
            uniquingKeysWith: { first, _ in first })
        return RunListColumn(
            runs: model.visibleRuns, openID: openRowID, now: now(),
            searchText: $model.searchText, filter: $model.filter,
            emptyMessage: model.runs.isEmpty ? nil : Self.nothingFound,
            loading: isLoading,
            chip: { model.changes.chip(for: $0) }, duration: { model.duration(of: $0) },
            onSelect: { open($0) }, onReview: { showChanges($0) },
            onStop: { stopping = $0 },
            onRename: { run, name in Task { await model.rename(run.id, to: name) } },
            onPin: { run, pinned in Task { await model.setPinned(run.id, pinned) } },
            onDelete: { run, ids in Task { await model.delete(run: run.id, chainIDs: ids) } },
            diskUse: { await model.diskUse(of: $0.id) },
            chainCount: { chains[$0.id]?.count ?? 1 },
            chainRuns: { chains[$0.id] ?? [$0] },
            // With no run yet the page's own button is the one main action.
            onNewRun: model.runs.isEmpty ? nil : { model.newRunShown = true },
            // Changes has a main action of its own, "Approve and apply".
            quietNewRun: openRun != nil && traceTab == .changes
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
            // A scroll, so a low window cuts nothing of it.
            GeometryReader { geometry in
                AvScroll {
                    noRun
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        }
    }

    /// The place of the run while none is open: the service has not answered yet, it is away, no
    /// run was ever started, or the filter hides them all.
    @ViewBuilder private var noRun: some View {
        if !model.runs.isEmpty {
            ProblemStateView.nothingFound(
                model.searchText, message: Self.nothingFound, actionTitle: "Show all runs"
            ) {
                model.searchText = ""
                model.filter = .all
            }
        } else if isLoading {
            LoadingStateView(sentence: Self.loadingSentence)
        } else if !model.service.isRunning {
            ProblemStateView(
                .offline, title: "Your runs do not show now",
                message: "Aviary cannot reach its background service, which keeps the list.",
                kept: "The runs themselves are not changed.")
        } else {
            firstUse
        }
    }

    /// First use: the raven, what to do, the one button for it and the way from a terminal.
    private var firstUse: some View {
        VStack(spacing: Tokens.Spacing.l) {
            RavenMark().frame(width: Self.ravenSide, height: Self.ravenSide)
            VStack(spacing: Tokens.Spacing.s) {
                Text("Tell an agent what to do")
                    .avStyle("dialogTitle")
                    .foregroundStyle(Color.av.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text("Every run works in a machine of its own.")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
            }
            Button("New Run") { model.newRunShown = true }.buttonStyle(.primaryPill)
            Text(emptyMessage)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: Tokens.Reading.width)
        .padding(.vertical, Tokens.Spacing.xl)
    }

    private static let ravenSide: CGFloat = Tokens.Spacing.xl * 4
    static let loadingSentence = "Loading the runs"
    static let nothingFound = "No run fits the filter and the search."

    /// Until the background service has answered for the first time.
    private var isLoading: Bool { model.runs.isEmpty && model.service == .starting }

    /// Option-Command-L opens and closes the run list, as its button in the title row does. The
    /// button here is only the key: it is not drawn, not reached with Tab and not read.
    @ViewBuilder private var runListKey: some View {
        if let onToggleRunList {
            Button("Show or hide the run list", action: onToggleRunList)
                .keyboardShortcut("l", modifiers: [.command, .option])
                .buttonStyle(.plain)
                .focusable(false)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// The run's title in the page title style, then its state and marks: beside the title where
    /// they fit, else under it. The run's actions (Resume, Stop, Pause) are in the Terminal card's
    /// top bar; Stop and Review are also in the list's disclosure.
    private func traceHeader(_ run: RunSummary) -> some View {
        let name = RunListColumn.name(run)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.m) {
                title(name).lineLimit(1).fixedSize()
                marks(run)
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                title(name).lineLimit(3)
                marks(run)
            }
        }
    }

    private func title(_ name: String) -> some View {
        Text(verbatim: name)
            .avStyle("pageTitle")
            .foregroundStyle(Color.av.textPrimary)
            .help(name)
            .accessibilityAddTraits(.isHeader)
    }

    private func marks(_ run: RunSummary) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            StatusPill(
                state: AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed)
            if KeepRunningText.isMarked(run) { KeepRunningMark() }
            if RunLegacy.isLegacy(run) { LegacyTag() }
            if let chain = model.chain(of: run.id), chain.count > 1 {
                chainMenu(chain, open: run)
            }
        }
    }

    /// The runs of the open run's chain of resumes, newest first: the list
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
            HStack(spacing: Tokens.Spacing.xs) {
                Text("Run \(position) of \(chain.count)")
                Image(systemName: "chevron.down").accessibilityHidden(true)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.secondaryPill)
        .menuIndicator(.hidden)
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

    /// The session panel goes to the page's right panel column, not into the trace.
    private func traceContent(_ run: RunSummary) -> some View {
        traceGroup(run)
            .environment(\.showBuild, model.isBuilding ? onOpenImages : nil)
            .environment(\.retryService) { [model] in
                Task {
                    await model.retryService()
                    await model.refresh()
                }
            }
    }

    private func traceGroup(_ run: RunSummary) -> some View {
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
                    shells: model.shells,
                    onOpenRun: { id in
                        model.selectedRunID = id
                        traceTab = .terminal
                    })
            }
        }
        .id(run.id)
    }

    private func open(_ run: RunSummary) {
        model.selectedRunID = run.id
        traceTab = .terminal
    }

    /// Play on an ended run: the new run opens on its Terminal tab. A refusal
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

    /// The run's changes are a tab of its own page.
    private func showChanges(_ run: RunSummary) {
        model.selectedRunID = run.id
        traceTab = .changes
    }

    private var stopAlertShown: Binding<Bool> {
        Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } })
    }

    /// Under the button of the first use: how a run starts in a terminal. The command
    /// words come from the bundled agent definitions, so with Codex it reads
    /// "run claude or codex".
    private var emptyMessage: String {
        let commands = RunsRowMapper.agentCommands
        let last = commands.last ?? ""
        let words =
            commands.count < 2
            ? last : commands.dropLast().joined(separator: ", ") + " or " + last
        return "Or open Terminal, go to a project folder and run \(words)."
    }

}

/// One row of the runs list: no button of any kind. A click opens the run; the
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
        // One click opens the run in trace mode; so do Return and Space.
        .onTapGesture(perform: onOpen)
        .modifier(RowKeys(onOpen: onOpen))
        .accessibilityAction(named: "Open", onOpen)
    }
}

/// Turns a `RunSummary` into what `RunRow` shows.
enum RunsRowMapper {
    /// The change chip of the design system for a daemon chip. The run state and the change
    /// status stay apart: a pending change and a direct write differ in symbol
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
            id: run.id, agentName: agentName(run.agentId), projectName: RunNaming.project(run),
            state: state,
            elapsed: started.map { now.timeIntervalSince($0) },
            endedAgo: ended.map { now.timeIntervalSince($0) },
            change: changeStatus(chip), toReview: chip.toReview, applied: chip.applied,
            legacy: RunLegacy.isLegacy(run))
    }

    /// The agents of the definitions bundled with the app. A name comes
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

    /// The catalog's name of the agent; else its definition's; any other id is shown as it is.
    static func agentName(_ id: String, catalog: [SetupAgent]) -> String {
        if let agent = catalog.first(where: { $0.id == id }) { return agent.title }
        return SessionSettingsText.agentName(id: id) ?? id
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
    /// The chip text, as the Info rows and the tests read it.
    static func changeText(_ chip: RunChangeChip) -> String {
        changeStatus(chip).chipText(toReview: chip.toReview, applied: chip.applied)
    }
}
