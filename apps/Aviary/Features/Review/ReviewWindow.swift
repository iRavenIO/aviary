import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The id of the Review window scene. The window shows one run, named by the scene's value.
enum ReviewWindowID {
    static let scene = "review"
    /// Spec 5.12: the window opens at 1100 x 760.
    static let width: CGFloat = 1100
    static let height: CGFloat = 760
}

/// The title of the window (spec 5.12): "Review changes - Claude Code - my-project".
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
    /// Amendment C68: the run's trace while it goes on, so Apply of the live set follows the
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
                EmptyStateView(
                    symbol: "doc.text.magnifyingglass", tint: .violet, title: "Review changes",
                    message: "No run to review.")
            } else if appModel.changesClient == nil {
                EmptyStateView(
                    symbol: "exclamationmark.triangle", tint: .amber, title: "Review changes",
                    message: "Aviary's background service is not available.")
            } else {
                LoadingStateView(sentence: "Reading the changes of this run.")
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
        // C64: after a full apply the window closes by itself and the main window shows the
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

/// The window itself (spec 5.12): header, file list, diff, bottom bar. No logic: it reads and
/// calls the model. Every name from the guest is shown with `Text(verbatim:)`, so it is text and
/// never markup or a link.
struct ReviewView: View {
    @Bindable var model: ReviewModel
    let title: String
    let onLater: () -> Void
    /// In a narrow place (the run's page) the header is smaller. The file tree sits at the left.
    var compact = false
    @State private var confirmingDiscard = false
    /// The file tree at the left: shown or folded away, and its width (a drag of its edge).
    @State private var panelShown = true
    @State private var panelWidth: CGFloat = 280
    /// Which action the model's one busy flag belongs to, so only that button shows a spinner.
    @State private var applying = false
    @State private var discarding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            banners
            HStack(spacing: 0) {
                if panelShown {
                    ReviewTreePanel(model: model)
                        .frame(width: panelWidth)
                    ReviewPanelHandle(width: $panelWidth)
                }
                ReviewDiffColumn(model: model, panelShown: $panelShown)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            bottomBar
        }
        .background(Color.av.bgWindow)
        .navigationTitle(title)
        .confirmationDialog(
            "Discard these changes?", isPresented: $confirmingDiscard, titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) {
                Task {
                    discarding = true
                    await model.discard()
                    discarding = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The agent's changes are dropped. Your project stays as it is.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Tokens.Spacing.m) {
            // The window shows the summary in the page title style; the run's page, where a
            // title already sits above, keeps the smaller line.
            Text(verbatim: model.headerText)
                .avStyle(compact ? "bodyStrong" : "pageTitle")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel("Summary: \(model.headerText)")
            if let text = model.attentionChipText { chip(text) }
            if let text = model.conflictChipText { chip(text) }
            Spacer(minLength: 0)
        }
        .padding(Tokens.Spacing.m)
    }

    private func chip(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .background(Color.av.bgRaised, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
    }

    // MARK: Banners

    @ViewBuilder private var banners: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let text = model.warningText { note(text, error: false) }
            if let text = model.carriedNote { note(text, error: false) }
            if let text = model.liveNote { note(text, error: false) }
            if let text = model.filterNote { note(text, error: false) }
            if let text = model.errorText { note(text, error: true) }
            if model.interrupted != nil { interruptedPrompt }
            if let outcome = model.outcome { outcomeView(outcome) }
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(
            .vertical,
            model.warningText == nil && model.errorText == nil && model.carriedNote == nil
                && model.interrupted == nil && model.outcome == nil ? 0 : Tokens.Spacing.s)
    }

    private func note(_ text: String, error: Bool) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(error ? Color.av.errorWord : Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(error ? "Error: \(text)" : "Warning: \(text)")
    }

    /// The Finish or Undo choice for an apply that a crash cut short (rulings H22, H25).
    private var interruptedPrompt: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("An earlier apply was cut short. Finish it, or undo what it wrote.")
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            HStack(spacing: Tokens.Spacing.s) {
                Button("Finish") { Task { await model.resume(.finish) } }
                    .buttonStyle(.secondaryPill)
                    .accessibilityLabel("Finish the interrupted apply")
                Button("Undo") { Task { await model.resume(.undo) } }
                    .buttonStyle(.secondaryPill)
                    .accessibilityLabel("Undo the interrupted apply")
            }
            .disabled(model.isBusy)
        }
        .padding(Tokens.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .bannerCard()
    }

    private func outcomeView(_ outcome: ReviewOutcome) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: outcome.headline)
                    .avStyle("bodyStrong")
                    .foregroundStyle(
                        outcome.kind == .applied || outcome.kind == .undone
                            ? Color.av.textPrimary : Color.av.errorWord)
                if outcome.kind == .applied && model.canUndo {
                    Button("Undo") { Task { await model.undo() } }
                        .buttonStyle(.secondaryPill)
                        .accessibilityLabel("Undo the last apply")
                }
            }
            if let stopped = outcome.stoppedRow {
                // H34: the row that stopped the apply.
                Text(verbatim: "Stopped at \(stopped)")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.errorWord)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .accessibilityLabel("The apply stopped at \(stopped)")
            }
            ForEach(Array(outcome.details.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !outcome.kept.isEmpty {
                Text("Left alone because they changed since:")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                ForEach(Array(outcome.kept.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(Tokens.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .bannerCard()
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        HStack(spacing: Tokens.Spacing.s) {
            // Apply and Discard carry their own spinner; any other wait shows this one.
            if model.isBusy && !applying && !discarding { ProgressView().controlSize(.small) }
            if let reason = model.applyBlockedReason {
                Text(verbatim: reason)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            // The live change set of a running run can be applied at a turn end (C68), never
            // discarded.
            if !model.isLive {
                Button("Discard…") { confirmingDiscard = true }
                    .buttonStyle(.destructivePill(busy: discarding))
                    .disabled(!model.canDiscard && !discarding)
                    .accessibilityLabel("Discard these changes")
            }
            Button("Later", action: onLater)
                .buttonStyle(.secondaryPill)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Decide later")
            // C64: no primary button once nothing is left to apply. C68: a live set is applied
            // at a turn end; while the agent works Apply is off with the reason beside it.
            if !model.isFullyApplied, let approveTitle = model.approveTitle {
                Button(approveTitle) {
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
                .accessibilityHint(model.applyBlockedReason ?? "")
            }
        }
        .padding(Tokens.Spacing.m)
    }
}

/// The three choices of a conflicting row and its three columns (spec 5.12).
struct ReviewConflictChoices: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow

    var body: some View {
        let path = row.change.path
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .top, spacing: Tokens.Spacing.s) {
                column("Baseline", row.change.baseHash.map(Formatting.shortDigest) ?? "absent")
                column("Yours", "changed since the checkpoint")
                column("Agent's", row.change.agentHash.map(Formatting.shortDigest) ?? "absent")
            }
            Picker(
                "Choice",
                selection: Binding(
                    get: { model.resolutions[path] },
                    set: { model.resolve(path, as: $0) })
            ) {
                Text("Choose…").tag(ChangeResolution?.none)
                ForEach(model.resolutionChoices(for: path), id: \.self) { choice in
                    Text(Self.title(choice)).tag(ChangeResolution?.some(choice))
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .accessibilityLabel("Resolve the conflict in \(row.displayPath)")
        }
    }

    private func column(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).avStyle("caption").foregroundStyle(Color.av.textSecondary)
            Text(verbatim: value).avStyle("mono").foregroundStyle(Color.av.textPrimary)
                .lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func title(_ choice: ChangeResolution) -> String {
        switch choice {
        case .keepMine: "Keep mine"
        case .takeAgents: "Take agent's"
        case .keepBoth: "Keep both"
        }
    }
}

/// The frames of the Review window's own cards (ruling G11), drawn from the same tokens as the
/// shared page card, which pads its content more than these dense parts can take.
extension View {
    /// A notice inside the window (an interrupted apply, the outcome): the card fill and edge.
    fileprivate func bannerCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
        return
            self
            .background(Color.av.bgCard, in: shape)
            .overlay(shape.strokeBorder(Color.av.edgeGradient, lineWidth: PageLayout.cardBorder))
    }

    /// The one framed card around a diff, with the radius of the Terminal card. The diff text
    /// inside keeps its own look.
    func diffCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        return
            self
            .background(Color.av.bgCard, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.av.edgeGradient, lineWidth: PageLayout.cardBorder))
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

    /// Spec 5.7: "Binary file, 1.2 MB".
    static func binary(_ diff: FileDiffReply) -> String {
        guard let size = diff.headSize ?? diff.baseSize else { return "Binary file" }
        return "Binary file, " + Formatting.byteSize(size)
    }

    static func reason(_ reason: String) -> String {
        switch reason {
        case "symlink": "A symbolic link. Aviary does not apply it."
        case "special": "A special file. Aviary does not apply it."
        case "folder": "A folder."
        case "absent": "The file is absent."
        default: "No text diff for this file."
        }
    }
}
