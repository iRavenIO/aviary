import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The id of the Review window scene. The window shows one run, named by the scene's value.
enum ReviewWindowID {
    static let scene = "review"
    /// The window opens at 1100 x 760.
    static let width: CGFloat = 1100
    static let height: CGFloat = 760
}

/// The title of the window: "Review changes - Claude Code - my-project".
enum ReviewTitle {
    static func text(run: RunSummary?, runId: String) -> String {
        guard let run else { return "Review changes - \(runId)" }
        return "Review changes - \(RunsRowMapper.agentName(run.agentId)) - \(run.projectId)"
    }
}

/// Opens the Review window for an `aviary://review/<run-id>` URL. Any other URL is ignored.
struct ReviewURLOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onOpenURL { url in
            guard let runId = ReviewURL.parse(url) else { return }
            openWindow(id: ReviewWindowID.scene, value: runId)
        }
    }
}

/// The content of one Review window. It makes the model for its run.
struct ReviewWindowRoot: View {
    let appModel: AppModel
    let runId: String?
    @State private var review: ReviewModel?
    /// The run's trace while it goes on, so Apply of the live set follows the
    /// agent's turns without reopening the window.
    @State private var feed: EventFeed?
    @Environment(\.dismiss) private var dismiss

    private struct LiveKey: Hashable {
        let marker: Int64?
        let ended: Int
        let working: Bool
    }

    private var liveKey: LiveKey {
        let events = feed?.events ?? []
        return LiveKey(
            marker: LiveChanges.liveMarker(events: events),
            ended: LiveChanges.endedTurns(events: events).count,
            working: LiveChanges.isWorking(events: events))
    }

    var body: some View {
        Group {
            if let runId, let review {
                ReviewView(
                    model: review,
                    title: ReviewTitle.text(
                        run: appModel.runs.first { $0.id == runId }, runId: runId),
                    onLater: { dismiss() })
            } else if runId == nil {
                ReviewWindowNoContent(state: .noRun) { dismiss() }
            } else if appModel.changesClient == nil {
                ReviewWindowNoContent(state: .serviceAway) { dismiss() }
            } else {
                ReviewWindowNoContent(state: .loading) { dismiss() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.av.bgWindow)
        .frame(minWidth: 800, minHeight: 520)
        .task(id: runId) { await open() }
        // Once a run with a live set has ended, the window opens again on the final set.
        .task(id: runEnded) {
            if runEnded {
                feed?.hide()
                if review?.isLive == true { await open() }
            }
        }
        .task(id: liveKey) {
            let events = feed?.events ?? []
            await review?.follow(
                endedTurns: LiveChanges.endedTurns(events: events),
                liveMarker: LiveChanges.liveMarker(events: events),
                working: LiveChanges.isWorking(events: events))
        }
        .onDisappear { feed?.hide() }
        // After a full apply the window closes by itself and the main window shows the
        // notice. A part apply keeps the window open. An Undo before the delay ends keeps it
        // open too.
        .task(id: review?.appliedNotice) {
            guard let notice = review?.appliedNotice else { return }
            if await AppliedNotices.shared.handOver(notice, stillHeld: { review?.appliedNotice }) {
                dismiss()
            }
        }
    }

    /// The run is known and no longer active.
    private var runEnded: Bool {
        guard let run = appModel.runs.first(where: { $0.id == runId }) else { return false }
        return !Formatting.isActive(run.state)
    }

    /// Reads the run's newest change set into a new model.
    private func open() async {
        guard let runId, let client = appModel.changesClient else { return }
        let made = ReviewModel(
            runId: runId, client: client,
            projectName: appModel.runs.first { $0.id == runId }?.projectId)
        let changes = appModel.changes
        made.didChange = { changes.invalidate(runId) }
        review = made
        await made.load()
        if made.isLive, feed == nil, let events = appModel.changesClient as? any EventsClient {
            let made = EventFeed(client: events, runId: runId)
            feed = made
            made.show(runActive: true)
        }
    }
}

/// The window while it has no change set to show.
struct ReviewWindowNoContent: View {
    enum State { case noRun, serviceAway, loading }
    let state: State
    let onClose: () -> Void

    var body: some View {
        switch state {
        case .noRun:
            EmptyStateView(
                symbol: Tokens.Icons.Thing.changes.symbol, title: "No run to review",
                message: "Open a run from Review or Runs to read its changes.",
                actionTitle: "Close", action: onClose)
        case .serviceAway:
            ProblemStateView(
                .offline, title: "The changes cannot be read",
                message: "Aviary's background service is not available. The changes are kept.",
                actionTitle: "Close", action: onClose)
        case .loading:
            HStack(alignment: .top, spacing: Tokens.Spacing.xl) {
                LoadingStateView(
                    sentence: "Reading the changes of this run.", shape: .text(lines: 5)
                )
                .frame(width: ReviewView.windowPanel)
                LoadingStateView(sentence: "Reading the diffs.", shape: .text(lines: 9))
            }
            .padding(Tokens.Spacing.l)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}

/// The window itself: header, file list, diff, bottom bar. No logic: it reads and
/// calls the model. Every name from the guest is shown with `Text(verbatim:)`, so it is text and
/// never markup or a link.
struct ReviewView: View {
    @Bindable var model: ReviewModel
    let title: String
    let onLater: () -> Void
    /// In the run's page: the head is smaller, the view is one card, and the file tree starts folded
    /// where the diff would keep too little width.
    var compact = false
    /// A control at the end of the head, such as the history of a file.
    var accessory: AnyView? = nil
    @State private var confirmingDiscard = false
    /// Whether the person showed or folded the file tree; nil leaves it to the width.
    @State private var panelChoice: Bool?
    /// The width of the tree when the person dragged its edge.
    @State private var panelWidth: CGFloat?
    @State private var width = 0.0
    @Environment(\.avStaticLayout) private var staticLayout
    /// Which action the model's one busy flag belongs to, so only that button shows a spinner.
    @State private var applying = false
    @State private var discarding = false

    /// Under this width the tree is folded at first, and stands above the diffs when it is opened:
    /// the diff needs the width.
    static let leastSideWidth = 700.0
    /// The width of the tree beside the diffs, in the run's page and in the window.
    static let compactPanel: CGFloat = 180
    static let windowPanel: CGFloat = 280
    /// The share of the height an open tree takes above the diffs.
    static let panelShare = 0.4

    /// Whether the tree is shown where nobody chose it.
    static func showsPanel(choice: Bool?, width: Double) -> Bool {
        choice ?? (width >= leastSideWidth)
    }

    var body: some View {
        if compact { page.diffCard() } else { page.background(Color.av.bgWindow) }
    }

    @ViewBuilder private var page: some View {
        if staticLayout {
            // A picture is drawn in one pass, so the width is read in place.
            GeometryReader { proxy in layout(proxy.size.width) }
        } else {
            layout(width)
                .onGeometryChange(for: Double.self, of: { $0.size.width }, action: { width = $0 })
        }
    }

    private func layout(_ width: Double) -> some View {
        let shown = Self.showsPanel(choice: panelChoice, width: width)
        return VStack(alignment: .leading, spacing: 0) {
            header(panelShown: shown)
            Divider().overlay(Color.av.separator)
            banners
            if width < Self.leastSideWidth {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        if shown {
                            ReviewTreePanel(model: model)
                                .frame(height: proxy.size.height * Self.panelShare)
                            Divider().overlay(Color.av.separator)
                        }
                        diffs
                    }
                }
            } else {
                HStack(spacing: 0) {
                    if shown {
                        let least = compact ? Self.compactPanel : Self.windowPanel
                        ReviewTreePanel(model: model)
                            .frame(width: panelWidth ?? least)
                        ReviewPanelHandle(
                            width: Binding(
                                get: { panelWidth ?? least }, set: { panelWidth = $0 }))
                    }
                    diffs
                }
            }
            Divider().overlay(Color.av.separator)
            bottomBar
        }
        .navigationTitle(title)
        .confirmationDialog(
            "Discard these changes?", isPresented: $confirmingDiscard, titleVisibility: .visible
        ) {
            Button("Discard changes", role: .destructive) {
                guard !discarding else { return }
                Task {
                    discarding = true
                    await model.discard()
                    discarding = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: model.discardMessage)
        }
    }

    private var diffs: some View {
        ReviewDiffColumn(model: model).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Header

    private func header(panelShown: Bool) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            IconButton(
                symbol: "sidebar.left",
                label: panelShown ? "Hide the file list" : "Show the file list", kind: .quiet
            ) { panelChoice = !panelShown }
            headerWords
            Spacer(minLength: 0)
            if let accessory { accessory }
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.s)
    }

    /// What the set holds and how far the person has read it, on one line or, with little width, on
    /// two.
    private var headerWords: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.m) { headerParts }
            VStack(alignment: .leading, spacing: 0) { headerParts }
        }
    }

    @ViewBuilder private var headerParts: some View {
        // The window shows the summary in the page title style; the run's page, where a
        // title already sits above, keeps the smaller line.
        Text(verbatim: model.titleText)
            .avStyle(compact ? "bodyStrong" : "pageTitle")
            .foregroundStyle(Color.av.textPrimary)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel("Summary: \(model.titleText)")
        let reading = [model.liveNote, model.rows.isEmpty ? nil : model.viewedText]
            .compactMap { $0 }.joined(separator: " ")
        if !reading.isEmpty {
            Text(verbatim: reading)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    // MARK: Banners

    private var notes: [String] {
        [model.warningText, model.missingRowsText, model.carriedNote, model.filterNote]
            .compactMap { $0 }
    }

    /// An error over an empty list stands in the place of the diffs, with "Try again".
    private var errorNote: String? { model.rows.isEmpty ? nil : model.errorText }

    @ViewBuilder private var banners: some View {
        let attention = model.attentionCount
        if !notes.isEmpty || errorNote != nil || model.interrupted != nil || model.outcome != nil
            || attention > 0 || model.conflictCount > 0
        {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                if model.interrupted != nil { interruptedPrompt }
                if let errorNote { ResultLine(text: errorNote, tone: .failure) }
                if let outcome = model.outcome { ReviewOutcomeView(model: model, outcome: outcome) }
                ForEach(notes, id: \.self) { DiffNote($0, warns: true) }
                if let text = model.conflictChipText {
                    DiffNote(text, warns: true)
                }
                if attention > 0 { attentionNote }
            }
            .padding(.horizontal, Tokens.Spacing.m)
            .padding(.vertical, Tokens.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider().overlay(Color.av.separator)
        }
    }

    /// How many files need a careful read, and the way to them one by one.
    private var attentionNote: some View {
        HStack(spacing: Tokens.Spacing.m) {
            if let text = model.attentionChipText { DiffNote(text, warns: true) }
            if let next = model.nextAttention {
                Button(model.attentionCount == 1 ? "Show it" : "Show the next one") {
                    if !model.columnRows.contains(where: { $0.change.path == next }) {
                        model.filterQuery = ""
                    }
                    model.reveal(next)
                }
                .buttonStyle(.quietPill)
                .accessibilityLabel("Show the next file that needs attention")
            }
        }
    }

    /// The Finish or Undo choice for an apply that a crash cut short.
    private var interruptedPrompt: some View {
        NoticeCard(
            title: "An earlier apply was cut short",
            message: "Finish it, or undo what it wrote. Until then nothing else can be applied.",
            symbol: Tokens.Icons.State.warning.symbol, tone: Color.av.relaxed, busy: model.isBusy
        ) {
            Button("Finish") { Task { await model.resume(.finish) } }
                .buttonStyle(.secondaryPill)
                .disabled(model.isBusy)
                .accessibilityLabel("Finish the interrupted apply")
            Button("Undo") { Task { await model.resume(.undo) } }
                .buttonStyle(.secondaryPill)
                .disabled(model.isBusy)
                .accessibilityLabel("Undo the interrupted apply")
        }
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let reason = model.applyBlockedReason ?? model.applyHint {
                Text(verbatim: reason)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Tokens.Spacing.s) {
                // The live change set of a running run can be applied at a turn end, never
                // discarded.
                if !model.isLive {
                    Button("Discard…") { confirmingDiscard = true }
                        .buttonStyle(.destructivePill(busy: discarding))
                        .disabled(!model.canDiscard && !discarding)
                        .accessibilityLabel("Discard these changes")
                }
                // Apply and Discard carry their own spinner; any other wait shows this one.
                if model.isBusy && !applying && !discarding && !staticLayout {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
                Button("Later", action: onLater)
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Decide later")
                // No primary button once nothing is left to apply. A live set is applied
                // at a turn end; while the agent works Apply is off with the reason above it.
                if !model.isFullyApplied, let approveTitle = model.approveTitle {
                    Button(approveTitle) {
                        guard !applying else { return }
                        Task {
                            applying = true
                            await model.apply()
                            applying = false
                        }
                    }
                    .buttonStyle(.primaryPill(busy: applying))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canApply && !applying)
                    .accessibilityLabel(model.applyTitle)
                    .accessibilityHint(model.applyBlockedReason ?? model.applyHint ?? "")
                }
            }
        }
        .padding(Tokens.Spacing.m)
    }
}

/// What an apply, an Undo or a resume did: a sign and a sentence, then the files it names. A long
/// list shows its first lines and opens to all of them, in a place of its own that scrolls.
struct ReviewOutcomeView: View {
    @Bindable var model: ReviewModel
    let outcome: ReviewOutcome
    @State private var showsAll = false

    static let firstLines = 4
    static let allHeight = 180.0

    static func sign(_ outcome: ReviewOutcome) -> (symbol: String, tone: Color) {
        switch outcome.kind {
        case .applied where outcome.unfinished, .undone where outcome.unfinished, .undoPending:
            (Tokens.Icons.State.warning.symbol, Color.av.relaxed)
        case .applied, .undone: (Tokens.Icons.State.done.symbol, Color.av.stateRunning)
        case .rolledBack: (Tokens.Icons.State.failed.symbol, Color.av.stateFailed)
        }
    }

    /// The row that stopped the apply comes first, what was left alone last.
    static func lines(_ outcome: ReviewOutcome) -> [String] {
        (outcome.stoppedRow.map { ["Stopped at \($0)"] } ?? []) + outcome.details
            + outcome.kept.map { "Left alone, because it changed since: \($0)" }
    }

    var body: some View {
        let sign = Self.sign(outcome)
        let lines = Self.lines(outcome)
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.m) {
            Image(systemName: sign.symbol)
                .foregroundStyle(sign.tone)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: outcome.headline)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if showsAll && lines.count > Self.firstLines {
                    AvScroll {
                        LazyVStack(alignment: .leading, spacing: Tokens.Spacing.xs) { texts(lines) }
                    }
                    .frame(maxHeight: Self.allHeight)
                } else {
                    texts(Array(lines.prefix(Self.firstLines)))
                }
                if lines.count > Self.firstLines {
                    Button(showsAll ? "Show less" : "Show all \(lines.count) lines") {
                        showsAll.toggle()
                    }
                    .buttonStyle(.quietPill)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if outcome.kind == .applied && model.canUndo {
                Button("Undo") { Task { await model.undo() } }
                    .buttonStyle(.secondaryPill)
                    .accessibilityLabel("Undo the last apply")
            }
        }
        .padding(Tokens.Spacing.m)
        .bannerCard()
    }

    private func texts(_ lines: [String]) -> some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
            Text(verbatim: line)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(3)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .help(line)
        }
    }
}

/// The three choices of a conflicting row and its three columns.
struct ReviewConflictChoices: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow

    var body: some View {
        let path = row.change.path
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .top, spacing: Tokens.Spacing.s) {
                column(
                    "Before the run", row.change.baseHash.map(Formatting.shortDigest) ?? "absent")
                column("Yours", "changed since the checkpoint")
                column("Agent's", row.change.agentHash.map(Formatting.shortDigest) ?? "absent")
            }
            HStack(alignment: .center, spacing: Tokens.Spacing.m) {
                SettingsMenu(
                    "Resolve the conflict in \(ReviewText.marked(row.displayPath))",
                    picker: SettingsPicker(
                        options: [("", "Choose…")]
                            + model.resolutionChoices(for: path).map {
                                ($0.rawValue, Self.title($0))
                            },
                        selection: model.resolutions[path]?.rawValue ?? "",
                        onPick: { model.resolve(path, as: ChangeResolution(rawValue: $0)) }))
                Text(Self.meaning(model.resolutions[path]))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func column(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).avStyle("caption").foregroundStyle(Color.av.textSecondary)
            Text(verbatim: value).avStyle("mono").foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What the choice does to the file in the project.
    static func meaning(_ choice: ChangeResolution?) -> String {
        switch choice {
        case .keepMine: "Your file stays as it is."
        case .takeAgents: "The agent's version replaces yours."
        case .keepBoth: "Your file stays, and the agent's version is written beside it."
        case nil: "You and the agent both changed this file."
        }
    }

    static func title(_ choice: ChangeResolution) -> String {
        switch choice {
        case .keepMine: "Keep mine"
        case .takeAgents: "Take agent's"
        case .keepBoth: "Keep both"
        }
    }
}

/// The frames of the Review window's own cards, drawn from the same tokens as the
/// shared page card, which pads its content more than these dense parts can take.
extension View {
    /// A notice inside the window (an interrupted apply, the outcome): the card fill and edge.
    fileprivate func bannerCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
        return
            self
            .background(Color.av.bgCard, in: shape)
            .overlay(shape.strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
    }

    /// The one framed card around a diff, with the radius of the Terminal card. The diff text
    /// inside keeps its own look.
    func diffCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        return
            self
            .background(Color.av.bgCard, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
    }
}

/// The texts of the diff pane, apart from the view so a test can read them.
enum ReviewDiffText {
    static func line(_ line: DiffLine) -> String {
        let mark: String
        switch line.op {
        case .added: mark = "+"
        case .removed: mark = "-"
        case .context: mark = " "
        }
        return mark + ReviewText.safe(DiffRows.text(line.text))
    }

    static func hunkHeader(_ hunk: DiffHunk) -> String {
        "@@ -\(hunk.baseStart),\(hunk.baseLines) +\(hunk.headStart),\(hunk.headLines) @@"
    }

    /// "Binary file, 1.2 MB".
    static func binary(_ diff: FileDiffReply) -> String {
        guard let size = diff.headSize ?? diff.baseSize else {
            return "Binary file. Its content cannot be shown."
        }
        return "Binary file, " + Formatting.byteSize(size) + ". Its content cannot be shown."
    }

    static func reason(_ reason: String) -> String {
        switch reason {
        case "symlink": "A symbolic link. Aviary does not apply it."
        case "special": "A special file. Aviary does not apply it."
        case "folder": "A folder."
        case "absent": "The file is not there."
        default: "No text diff for this file."
        }
    }
}
