import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The left column of the session page (rulings E14, E67): search and filters at the top, then
/// the runs as short rows. The open run's row has a disclosure that shows the change chip, the
/// Info rows and the actions.
struct RunListColumn: View {
    let runs: [RunSummary]
    let openID: String?
    let now: Date
    @Binding var searchText: String
    @Binding var filter: RunFilter
    /// Shown instead of the rows when the list is empty; nil when there are no runs at all.
    var emptyMessage: String?
    let chip: (RunSummary) -> RunChangeChip
    let duration: (RunSummary) -> String?
    let onSelect: (RunSummary) -> Void
    let onReview: (RunSummary) -> Void
    let onStop: (RunSummary) -> Void
    /// Saves a new name; an empty name clears the title (ruling E69).
    var onRename: (RunSummary, String) -> Void = { _, _ in }
    /// Pins or unpins a run (ruling E69).
    var onPin: (RunSummary, Bool) -> Void = { _, _ in }
    /// Deletes an ended run after the person confirmed it (ruling E80).
    var onDelete: (RunSummary) -> Void = { _ in }
    /// Asks the daemon for a run's real size for the Delete confirmation (ruling E86); nil
    /// when the call fails. The confirmation shows at once and never waits for it.
    var diskUse: (RunSummary) async -> Int64? = { _ in nil }
    /// How many runs the chain of resumes of a row's run holds (amendment C60); 1 for none.
    var chainCount: (RunSummary) -> Int = { _ in 1 }
    /// Opens the New Run sheet (group N); nil shows no New Run button.
    var onNewRun: (() -> Void)?
    /// Where the sort choice is kept.
    var defaults: UserDefaults = .standard
    /// The open run's details start closed, and close again when another run is opened; the
    /// person opens them with the row's arrow.
    @State private var disclosed = false
    @State private var sort: RunSort
    @State private var renamingID: String?
    @State private var draft = ""
    /// The run whose Delete waits for the person's answer.
    @State private var deleting: RunSummary?
    /// The size the Delete confirmation names: the run's stored size, then the new one.
    @State private var deletingBytes: Int64?
    @FocusState private var searchFocused: Bool

    init(
        runs: [RunSummary], openID: String?, now: Date, searchText: Binding<String>,
        filter: Binding<RunFilter>, emptyMessage: String? = nil,
        chip: @escaping (RunSummary) -> RunChangeChip,
        duration: @escaping (RunSummary) -> String?,
        onSelect: @escaping (RunSummary) -> Void, onReview: @escaping (RunSummary) -> Void,
        onStop: @escaping (RunSummary) -> Void,
        onRename: @escaping (RunSummary, String) -> Void = { _, _ in },
        onPin: @escaping (RunSummary, Bool) -> Void = { _, _ in },
        onDelete: @escaping (RunSummary) -> Void = { _ in },
        diskUse: @escaping (RunSummary) async -> Int64? = { _ in nil },
        chainCount: @escaping (RunSummary) -> Int = { _ in 1 },
        onNewRun: (() -> Void)? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.runs = runs
        self.openID = openID
        self.now = now
        _searchText = searchText
        _filter = filter
        self.emptyMessage = emptyMessage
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
        self.onNewRun = onNewRun
        self.defaults = defaults
        _sort = State(initialValue: RunSort.stored(in: defaults))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            searchField
            FilterChips(
                options: RunFilter.allCases.map { (id: $0, title: $0.title) },
                selection: $filter)
            if runs.isEmpty, let emptyMessage {
                Text(emptyMessage)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
            rows
        }
        .alert(
            AppModel.deleteTitle(deleting.map(Self.name) ?? ""), isPresented: deleteAlertShown,
            presenting: deleting
        ) { run in
            Button("Delete", role: .destructive) { onDelete(run) }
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
        deletingBytes = run.diskBytes
        guard let bytes = await diskUse(run), !Task.isCancelled, deleting?.id == run.id else {
            return
        }
        deletingBytes = bytes
    }

    private var deleteAlertShown: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }

    /// The name of a run for the Delete confirmation: its own title, else the agent's name
    /// and the project.
    static func name(_ run: RunSummary) -> String {
        if let title = run.title, !title.isEmpty { return title }
        return "\(RunsRowMapper.agentName(run.agentId)) run in \(run.projectId)"
    }

    /// The run page's title: the run's own title once it was renamed, else the agent's name.
    static func name(_ run: RunSummary, plain: Bool) -> String {
        if let title = run.title, !title.isEmpty { return title }
        return plain ? RunsRowMapper.agentName(run.agentId) : name(run)
    }

    /// The search field in the field frame of the refresh (ruling G11): an inset fill, the
    /// field border, and the focus ring while it has the keyboard focus.
    private var searchField: some View {
        HStack(spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color.av.textTertiary)
                TextField("Search runs\u{2026}", text: $searchText)
                    .textFieldStyle(.plain)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .focused($searchFocused)
            }
            .padding(.horizontal, Tokens.Spacing.m)
            .frame(height: 32)
            .fieldFrame(focused: searchFocused)
            .accessibilityLabel("Search runs")
            sortMenu
            if let onNewRun {
                Button(action: onNewRun) {
                    Image(systemName: "plus")
                        .foregroundStyle(Color.av.textSecondary)
                }
                .buttonStyle(.plain)
                .iconChipFrame()
                .help("New Run (\u{2318}N)")
                .accessibilityLabel("New Run")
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
                .foregroundStyle(Color.av.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .iconChipFrame()
        .help("Sort by \(sort.label)")
        .accessibilityLabel("Sort runs, now by \(sort.label)")
        .onChange(of: sort) { _, new in new.store(in: defaults) }
        .onChange(of: openID) { _, _ in disclosed = false }
    }

    private var rows: some View {
        let parts = RunListOrder.sections(runs, sort: sort, query: "")
        return AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                if !parts.pinned.isEmpty {
                    sectionTitle("Pinned")
                    ForEach(parts.pinned, id: \.id) { rowView($0) }
                    if !parts.others.isEmpty { sectionTitle("Runs") }
                }
                ForEach(parts.others, id: \.id) { rowView($0) }
            }
            .padding(.trailing, Tokens.Spacing.m)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .avStyle("caption")
            .foregroundStyle(Color.av.textTertiary)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.top, Tokens.Spacing.xs)
    }

    private func rowView(_ run: RunSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            RunCompactRow(
                run: run, now: now, selected: run.id == openID,
                disclosed: run.id == openID ? $disclosed : nil, chainCount: chainCount(run),
                draft: renamingID == run.id ? $draft : nil,
                onCommit: { commitRename(run) }, onCancel: { renamingID = nil }
            )
            .contentShape(Rectangle())
            .onTapGesture { if renamingID != run.id { onSelect(run) } }
            .contextMenu {
                Button(run.pinned == true ? "Unpin" : "Pin") { onPin(run, run.pinned != true) }
                Button("Rename\u{2026}") {
                    draft = run.title ?? ""
                    renamingID = run.id
                }
                // Only an ended run can be deleted (ruling E80).
                if !Formatting.isActive(run.state) {
                    Divider()
                    Button("Delete\u{2026}", role: .destructive) { deleting = run }
                }
            }
            if run.id == openID, disclosed {
                RunDisclosure(
                    run: run, duration: duration(run), chip: chip(run),
                    onReview: { onReview(run) }, onStop: { onStop(run) })
            }
        }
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
    var disclosed: Binding<Bool>?
    /// How many runs the row's chain of resumes holds (amendment C60): shown when more than 1.
    var chainCount: Int = 1
    /// The name being typed while the run is renamed; nil otherwise. Return saves, Escape cancels.
    var draft: Binding<String>?
    var onCommit: () -> Void = {}
    var onCancel: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        let row = RunsRowMapper.model(run, now: now)
        HStack(alignment: .top, spacing: Tokens.Spacing.s) {
            StatusSquare(state: row.state, agent: row.agentColor)
                .padding(.top, Tokens.Spacing.xs)
            VStack(alignment: .leading, spacing: 2) {
                if let draft {
                    TextField("Name", text: draft)
                        .textFieldStyle(.plain)
                        .avStyle("bodyStrong")
                        .focused($focused)
                        .padding(.horizontal, Tokens.Spacing.s)
                        .padding(.vertical, Tokens.Spacing.xs)
                        .fieldFrame(focused: focused)
                        .onSubmit(onCommit)
                        .onExitCommand(perform: onCancel)
                        .onAppear { focused = true }
                        .accessibilityLabel("Run name")
                } else {
                    HStack(spacing: Tokens.Spacing.xs) {
                        if run.pinned == true {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color.av.textTertiary)
                                .accessibilityLabel("Pinned")
                        }
                        Text(title(row))
                            .avStyle("bodyStrong")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                    }
                }
                Text(caption(row))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                Text(row.projectName)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let disclosed {
                Button {
                    disclosed.wrappedValue.toggle()
                } label: {
                    Image(systemName: disclosed.wrappedValue ? "chevron.down" : "chevron.right")
                        .foregroundStyle(Color.av.textSecondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    disclosed.wrappedValue ? "Hide run details" : "Show run details")
            }
        }
        // A row card (design refresh plan, section 3.4): the selection fill, and the hover
        // light, since a click opens the run.
        .rowCardFrame(selected: selected, interactive: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title(row)), \(row.projectName)")
    }

    /// The state and its time, the number of runs of its chain when it has more than one
    /// (amendment C60), then the run's real size when it was measured (ruling E86).
    private func caption(_ row: RunRowModel) -> String {
        var text = RunRowText.subtitle(
            state: row.state, elapsed: row.elapsed, endedAgo: row.endedAgo)
        if chainCount > 1 { text += " · \(chainCount) runs" }
        guard let size = DiskUseText.caption(run) else { return text }
        return "\(text) · \(size)"
    }

    /// The run's own title, else the agent's name.
    private func title(_ row: RunRowModel) -> String {
        if let title = run.title, !title.isEmpty { return title }
        return row.agentName
    }
}

/// Under the open run's name: the change chip, the Info rows and the actions.
struct RunDisclosure: View {
    let run: RunSummary
    let duration: String?
    let chip: RunChangeChip
    let onReview: () -> Void
    let onStop: () -> Void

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
                        .foregroundStyle(Color.av.textTertiary)
                    // Plain text only (ruling E11): never markdown, never a link.
                    Text(verbatim: row.value)
                        .font(Font.av(Tokens.textStyle(row.monospaced ? "mono" : "body")))
                        .foregroundStyle(Color.av.textSecondary)
                        // A path keeps two lines, cut in the middle; words wrap in full,
                        // so the Disk use text (ruling E86) is never cut.
                        .lineLimit(row.monospaced ? 2 : nil)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: !row.monospaced)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
            actions
        }
        .padding(.leading, Tokens.Spacing.xl + Tokens.Spacing.s)
        .padding(.trailing, Tokens.Spacing.s)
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
        HStack(spacing: Tokens.Spacing.s) {
            if Formatting.isActive(run.state) {
                Button("Stop", role: .destructive, action: onStop)
                    .buttonStyle(.destructivePill)
            }
            if RunsRowMapper.hasChanges(chip) {
                Button("Review", action: onReview)
                    .buttonStyle(.secondaryPill)
                    .accessibilityLabel("Review changes of this run")
            }
            Menu {
                if RunsFolder.exists(run.outputFolder) {
                    Button("Show Output Folder") { RunsFolder.reveal(run.outputFolder) }
                }
                Button("Copy Run ID") { RunsFolder.copy(run.id) }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(Color.av.textSecondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .iconChipFrame()
            .accessibilityLabel("More actions")
        }
    }
}

/// The frames of the list column's own controls (ruling G11), drawn here because a `Menu`
/// takes no button style and the search field holds a symbol beside its text.
extension View {
    /// A field's frame: the inset fill, the field border, the focus ring while focused.
    func fieldFrame(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.field, style: .continuous)
        return
            self
            .background(Color.av.bgWindow, in: shape)
            .overlay(
                shape.strokeBorder(
                    focused ? Color.av.focusRing : Color.av.fieldBorder,
                    lineWidth: focused ? 2 : PageLayout.cardBorder))
    }

    /// An icon chip: a small capsule with a quiet fill and a hairline, for a menu's symbol.
    func iconChipFrame() -> some View {
        self
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .background(Color.av.bgRaised, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
            .contentShape(Capsule())
    }
}
