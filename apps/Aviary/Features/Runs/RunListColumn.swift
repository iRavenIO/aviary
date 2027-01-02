import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The left column of the session page: search and filters at the top, then
/// the runs as short rows. The open run's details (the change chip, the Info rows and the actions)
/// open under its row from its menu, or with the right arrow key. The up and down arrows go from
/// row to row and Return opens one.
struct RunListColumn: View {
    let runs: [RunSummary]
    let openID: String?
    let now: Date
    @Binding var searchText: String
    @Binding var filter: RunFilter
    /// Shown instead of the rows when the list is empty; nil when there are no runs at all.
    var emptyMessage: String?
    /// Whether the first list has not come yet; the rows then show their shape.
    var loading = false
    let chip: (RunSummary) -> RunChangeChip
    let duration: (RunSummary) -> String?
    let onSelect: (RunSummary) -> Void
    let onReview: (RunSummary) -> Void
    let onStop: (RunSummary) -> Void
    /// Saves a new name; an empty name clears the title.
    var onRename: (RunSummary, String) -> Void = { _, _ in }
    /// Pins or unpins a run.
    var onPin: (RunSummary, Bool) -> Void = { _, _ in }
    /// Deletes an ended run after the person confirmed it.
    var onDelete: (RunSummary, [String]) -> Void = { _, _ in }
    /// Asks the daemon for a run's real size for the Delete confirmation; nil
    /// when the call fails. The confirmation shows at once and never waits for it.
    var diskUse: (RunSummary) async -> Int64? = { _ in nil }
    /// How many runs the chain of resumes of a row's run holds; 1 for none.
    var chainCount: (RunSummary) -> Int = { _ in 1 }
    /// Every run of the chain of a row's run, newest first; the Delete confirmation sums their
    /// sizes.
    var chainRuns: (RunSummary) -> [RunSummary] = { [$0] }
    /// Opens the New Run sheet (group N); nil shows no New Run button.
    var onNewRun: (() -> Void)?
    /// Draws New Run without the accent, while the open tab has a main action of its own.
    var quietNewRun = false
    /// Where the sort choice is kept.
    var defaults: UserDefaults = .standard
    /// The open run's details start closed, and close again when another run is opened.
    @State private var disclosed = false
    @State private var sort: RunSort
    @State private var renamingID: String?
    @State private var draft = ""
    /// The run whose Delete waits for the person's answer.
    @State private var deleting: RunSummary?
    /// The size the Delete confirmation names: the run's stored size, then the new one.
    @State private var deletingBytes: Int64?
    /// The ids of the chain the confirmation counted, newest first.
    @State private var deletingChain: [String] = []
    /// The row that has the keyboard focus.
    @FocusState private var focusedRow: String?

    init(
        runs: [RunSummary], openID: String?, now: Date, searchText: Binding<String>,
        filter: Binding<RunFilter>, emptyMessage: String? = nil, loading: Bool = false,
        chip: @escaping (RunSummary) -> RunChangeChip,
        duration: @escaping (RunSummary) -> String?,
        onSelect: @escaping (RunSummary) -> Void, onReview: @escaping (RunSummary) -> Void,
        onStop: @escaping (RunSummary) -> Void,
        onRename: @escaping (RunSummary, String) -> Void = { _, _ in },
        onPin: @escaping (RunSummary, Bool) -> Void = { _, _ in },
        onDelete: @escaping (RunSummary, [String]) -> Void = { _, _ in },
        diskUse: @escaping (RunSummary) async -> Int64? = { _ in nil },
        chainCount: @escaping (RunSummary) -> Int = { _ in 1 },
        chainRuns: @escaping (RunSummary) -> [RunSummary] = { [$0] },
        onNewRun: (() -> Void)? = nil, quietNewRun: Bool = false,
        defaults: UserDefaults = .standard
    ) {
        self.runs = runs
        self.openID = openID
        self.now = now
        _searchText = searchText
        _filter = filter
        self.emptyMessage = emptyMessage
        self.loading = loading
        self.chip = chip
        self.duration = duration
        self.onSelect = onSelect
        self.onReview = onReview
        self.onStop = onStop
        self.onRename = onRename
        self.onPin = onPin
        self.onDelete = onDelete
        self.diskUse = diskUse
        self.chainCount = chainCount
        self.chainRuns = chainRuns
        self.onNewRun = onNewRun
        self.quietNewRun = quietNewRun
        self.defaults = defaults
        _sort = State(initialValue: RunSort.stored(in: defaults))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            searchField
            FilterChips(
                options: RunFilter.allCases.map { (id: $0, title: $0.title) },
                selection: $filter)
            if loading {
                LoadingStateView(sentence: RunsPage.loadingSentence, shape: .rows(5))
                    .padding(.trailing, Tokens.Spacing.m)
                Spacer(minLength: 0)
            } else {
                if runs.isEmpty, let emptyMessage {
                    Text(emptyMessage)
                        .avStyle("body")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                rows
            }
        }
        .alert(
            AppModel.deleteTitle(
                deleting.map(Self.name) ?? "", runs: deleting.map { chainCount($0) } ?? 1),
            isPresented: deleteAlertShown,
            presenting: deleting
        ) { run in
            Button("Delete run", role: .destructive) {
                // The chain the dialog counted, not one computed after it.
                onDelete(run, deletingChain.isEmpty ? chainRuns(run).map(\.id) : deletingChain)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(DiskUseText.deleteMessage(bytes: deletingBytes))
        }
        .task(id: deleting?.id) { await measureDeleting() }
    }

    /// Shows the stored size at once, then the one the daemon measures, if it answers while
    /// the confirmation is still open for the same run.
    private func measureDeleting() async {
        guard let run = deleting else { return }
        let chain = chainRuns(run)
        deletingChain = chain.map(\.id)
        deletingBytes = Self.sum(chain.map(\.diskBytes))
        var measured: [Int64?] = []
        for member in chain {
            let bytes = await diskUse(member)
            guard !Task.isCancelled, deleting?.id == run.id else { return }
            measured.append(bytes ?? member.diskBytes)
        }
        deletingBytes = Self.sum(measured)
    }

    /// The sum of the sizes of a chain's runs; nil when none is known.
    static func sum(_ sizes: [Int64?]) -> Int64? {
        let known = sizes.compactMap { $0 }
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    private var deleteAlertShown: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }

    /// The title of the Stop confirmation, here and in the Terminal tab.
    static func stopTitle(_ name: String) -> String { "Stop \u{201C}\(name)\u{201D}?" }

    /// The name of a run for the Delete confirmation: its own title, else the agent's name
    /// and the project.
    static func name(_ run: RunSummary) -> String {
        if let title = run.title, !title.isEmpty { return title }
        return RunNaming.name(run, agent: RunsRowMapper.agentName(run.agentId))
    }

    /// The run page's title: the run's own title once it was renamed, else the project and the
    /// agent.
    static func name(_ run: RunSummary, plain: Bool) -> String {
        if let title = run.title, !title.isEmpty { return title }
        return RunNaming.name(run, agent: RunsRowMapper.agentName(run.agentId))
    }

    /// The search field, the sort menu and New Run, the main action of the page.
    private var searchField: some View {
        HStack(spacing: Tokens.Spacing.s) {
            TextField("Search runs", text: $searchText)
                .aviaryField()
                .accessibilityLabel("Search runs")
            sortMenu
            if let onNewRun {
                IconButton(
                    symbol: "plus", label: "New Run", kind: quietNewRun ? .secondary : .primary,
                    action: onNewRun
                )
                .help("New Run (\u{2318}N)")
            }
        }
        .padding(.trailing, Tokens.Spacing.m)
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: $sort) {
                ForEach(RunSort.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .menuStyle(.button)
        .buttonStyle(RoundMenuStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort by \(sort.label)")
        .accessibilityLabel("Sort runs, now by \(sort.label)")
        .onChange(of: sort) { _, new in new.store(in: defaults) }
        .onChange(of: openID) { _, _ in disclosed = false }
    }

    private var rows: some View {
        let parts = RunListOrder.sections(runs, sort: sort, query: "")
        let order = (parts.pinned + parts.others).map(\.id)
        return ScrollViewReader { proxy in
            AvScroll {
                // Lazy: a list of thousands draws only what is seen.
                LazyVStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    if !parts.pinned.isEmpty {
                        sectionTitle("Pinned")
                        ForEach(parts.pinned, id: \.id) { rowView($0) }
                        if !parts.others.isEmpty { sectionTitle("Runs") }
                    }
                    ForEach(parts.others, id: \.id) { rowView($0) }
                }
                // Room for the focus ring, which stands outside a row.
                .padding(RowFocus.outset)
                .padding(.trailing, Tokens.Spacing.m - RowFocus.outset)
            }
            .padding(.leading, -RowFocus.outset)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard renamingID == nil, let focusedRow, let at = order.firstIndex(of: focusedRow)
                else { return .ignored }
                let next = at + (press.key == .upArrow ? -1 : 1)
                guard order.indices.contains(next) else { return .handled }
                proxy.scrollTo(order[next])
                self.focusedRow = order[next]
                return .handled
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .avStyle("section")
            .foregroundStyle(Color.av.textSecondary)
            .padding(.horizontal, Tokens.Spacing.m)
            .padding(.top, Tokens.Spacing.s)
            // 8 to the first row, with the space between two rows.
            .padding(.bottom, Tokens.Spacing.xs)
            .accessibilityAddTraits(.isHeader)
    }

    private func rowView(_ run: RunSummary) -> some View {
        let ended = !Formatting.isActive(run.state)
        return VStack(alignment: .leading, spacing: 0) {
            RunCompactRow(
                run: run, now: now, selected: run.id == openID,
                chainCount: chainCount(run),
                draft: renamingID == run.id ? $draft : nil,
                onCommit: { commitRename(run) }, onCancel: { renamingID = nil }
            )
            .contentShape(Rectangle())
            .onTapGesture { if renamingID != run.id { onSelect(run) } }
            .focused($focusedRow, equals: run.id)
            .modifier(RowKeys(enabled: renamingID != run.id, onOpen: { onSelect(run) }))
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                guard run.id == openID, renamingID == nil else { return .ignored }
                disclosed = press.key == .rightArrow
                return .handled
            }
            .accessibilityAction(named: "Rename") { beginRename(run) }
            .accessibilityActions {
                if run.id == openID { detailsButton }
            }
            .contextMenu {
                if run.id == openID {
                    detailsButton
                    Divider()
                }
                Button(run.pinned == true ? "Unpin" : "Pin") { onPin(run, run.pinned != true) }
                Button("Rename\u{2026}") { beginRename(run) }
                // Only an ended run can be deleted.
                if ended {
                    Divider()
                    Button("Delete\u{2026}", role: .destructive) { deleting = run }
                }
            }
            if run.id == openID, disclosed {
                RunDisclosure(
                    run: run, duration: duration(run), chip: chip(run),
                    onReview: { onReview(run) }, onStop: { onStop(run) },
                    onPin: { onPin(run, run.pinned != true) }, onRename: { beginRename(run) },
                    onDelete: ended ? { deleting = run } : nil)
            }
        }
    }

    private var detailsButton: some View {
        Button(disclosed ? "Hide Details" : "Show Details") { disclosed.toggle() }
    }

    private func beginRename(_ run: RunSummary) {
        draft = run.title ?? ""
        renamingID = run.id
    }

    private func commitRename(_ run: RunSummary) {
        renamingID = nil
        onRename(run, draft)
    }
}

/// A run as two short lines: the agent and project, then the state and its time.
struct RunCompactRow: View {
    let run: RunSummary
    let now: Date
    let selected: Bool
    /// How many runs the row's chain of resumes holds: shown when more than 1.
    var chainCount: Int = 1
    /// The name being typed while the run is renamed; nil otherwise. Return saves, Escape cancels.
    var draft: Binding<String>?
    var onCommit: () -> Void = {}
    var onCancel: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        let row = RunsRowMapper.model(run, now: now)
        VStack(alignment: .leading, spacing: 0) {
            if let draft {
                TextField("Name", text: draft)
                    .focused($focused)
                    .aviaryField()
                    .onSubmit(onCommit)
                    .onExitCommand(perform: onCancel)
                    .onAppear { focused = true }
                    .accessibilityLabel("Run name")
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
                    if KeepRunningText.isMarked(run) { KeepRunningMark() }
                    Text(title(row))
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(3)
                    if run.pinned == true {
                        Spacer(minLength: Tokens.Spacing.xs)
                        Image(systemName: "pin")
                            .font(.av(symbol: Tokens.SymbolSize.regular))
                            .foregroundStyle(Color.av.textTertiary)
                            .accessibilityLabel("Pinned")
                    }
                }
            }
            RunStateLine(row.state, caption(row), lines: 2)
        }
        .help(title(row))
        .frame(maxWidth: .infinity, alignment: .leading)
        .rowCardFrame(selected: selected, interactive: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title(row)), \(caption(row))")
    }

    /// The state and its time, the number of runs of its chain when it has more than one, then the run's real size when it was measured.
    private func caption(_ row: RunRowModel) -> String {
        var text = RunRowText.subtitle(
            state: row.state, elapsed: row.elapsed, endedAgo: row.endedAgo)
        if chainCount > 1 { text += " · \(chainCount) runs" }
        if let place = run.place {
            if place.standbySince != nil { text += " · waits for your Mac" }
            text += " · \(RunPlaceText.caption(place))"
        }
        guard let size = DiskUseText.caption(run) else { return text }
        return "\(text) · \(size)"
    }

    /// The run's own title, else the project and the agent.
    private func title(_ row: RunRowModel) -> String {
        if let title = run.title, !title.isEmpty { return title }
        return RunTitle.title(agent: row.agentName, project: row.projectName)
    }
}

/// Under the open run's name: the change chip, the Info rows and the actions.
struct RunDisclosure: View {
    let run: RunSummary
    let duration: String?
    let chip: RunChangeChip
    let onReview: () -> Void
    let onStop: () -> Void
    var onPin: (() -> Void)?
    var onRename: (() -> Void)?
    /// Nil for a run that has not ended.
    var onDelete: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            if RunsRowMapper.hasChanges(chip) {
                ChangeStatusChip(
                    RunsRowMapper.changeStatus(chip), toReview: chip.toReview,
                    applied: chip.applied)
            }
            ForEach(rows, id: \.key) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.key)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                    // Plain text only: never markdown, never a link.
                    Text(verbatim: row.value)
                        .font(Font.av(Tokens.textStyle(row.monospaced ? "mono" : "body")))
                        .foregroundStyle(Color.av.textPrimary)
                        // A path and the Disk use text wrap in full.
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
            actions
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.top, Tokens.Spacing.xs)
        .padding(.bottom, Tokens.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rows: [RunInfoRow] {
        let state = AviaryDesignSystem.RunState(rawValue: run.state.rawValue) ?? .failed
        return RunInfoRows.rows(
            for: run, agentName: RunsRowMapper.agentName(run.agentId), stateWord: state.word,
            changeText: RunsRowMapper.changeText(chip), duration: duration)
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.s) {
                buttons
                menu
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                buttons
                menu
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if Formatting.isActive(run.state) {
            Button("Stop", role: .destructive, action: onStop)
                .buttonStyle(.destructivePill)
        }
        if RunsRowMapper.hasChanges(chip) {
            Button("Review", action: onReview)
                .buttonStyle(.secondaryPill)
                .accessibilityLabel("Review changes of this run")
        }
    }

    /// What the row's own menu has too, so it can be reached without a right click.
    private var menu: some View {
        Menu {
            if let onPin { Button(run.pinned == true ? "Unpin" : "Pin", action: onPin) }
            if let onRename { Button("Rename\u{2026}", action: onRename) }
            if RunsFolder.exists(run.outputFolder) {
                Button("Show Output Folder") { RunsFolder.reveal(run.outputFolder) }
            }
            Button("Copy Run ID") { RunsFolder.copy(run.id) }
            if let onDelete {
                Divider()
                Button("Delete\u{2026}", role: .destructive, action: onDelete)
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(RoundMenuStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
        .accessibilityLabel("More actions")
    }
}

/// The focus ring of the views of this page: 2 pt wide and 2 pt away.
enum RowFocus {
    static let width: CGFloat = 2
    static let outset: CGFloat = Tokens.Spacing.xs
}

/// The keyboard of a row that opens a run: it takes the focus, shows it, and opens with Return or
/// Space.
struct RowKeys: ViewModifier {
    var enabled = true
    let onOpen: () -> Void
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(enabled, interactions: .activate)
            .focused($focused)
            .focusEffectDisabled()
            .cardFocusRing(focused && enabled, radius: Tokens.Radius.row)
            .onKeyPress(keys: [.return, .space]) { _ in
                guard focused, enabled else { return .ignored }
                onOpen()
                return .handled
            }
            .accessibilityAction(.default, onOpen)
    }
}

/// A round menu button of 32 pt with only a symbol, as `IconButton` draws a button.
struct RoundMenuStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RoundMenuBody(configuration: configuration)
    }

    private struct RoundMenuBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var focused
        @State private var hovered = false

        var body: some View {
            configuration.label
                .font(.av(symbol: Tokens.SymbolSize.large))
                .foregroundStyle(Color.av.textPrimary)
                .frame(width: Tokens.Control.height, height: Tokens.Control.height)
                .background(
                    hovered || configuration.isPressed ? Color.av.quietHover : Color.av.quiet,
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder)
                )
                .cardFocusRing(focused, radius: Tokens.Radius.capsule)
                .contentShape(Circle())
                .onHover { hovered = $0 }
                .focusEffectDisabled()
        }
    }
}

/// Frames for controls that cannot take the styles of the design system: a text editor and a menu
/// with a symbol of its own.
extension View {
    /// A field's frame: its ground, its line and the focus ring while focused.
    func fieldFrame(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.field, style: .continuous)
        return
            self
            .background(Color.av.field, in: shape)
            .overlay(shape.strokeBorder(Color.av.fieldBorder, lineWidth: PageLayout.cardBorder))
            .cardFocusRing(focused, radius: Tokens.Radius.field)
    }

    /// A quiet capsule as high as a button, for a menu's symbol.
    func iconChipFrame() -> some View {
        self
            .padding(.horizontal, Tokens.Spacing.s)
            .frame(minWidth: Tokens.Control.height, minHeight: Tokens.Control.height)
            .background(Color.av.quiet, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
            .contentShape(Capsule())
    }
}
