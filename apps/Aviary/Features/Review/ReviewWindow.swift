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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let runId, let review {
                ReviewView(
                    model: review,
                    title: ReviewTitle.text(
                        run: appModel.runs.first { $0.id == runId }, runId: runId),
                    onLater: { dismiss() })
            } else if runId == nil {
                Text("No run to review.")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if appModel.changesClient == nil {
                Text("Aviary's background service is not available.")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 800, minHeight: 520)
        .task(id: runId) {
            guard let runId, let client = appModel.changesClient else { return }
            let made = ReviewModel(runId: runId, client: client)
            let changes = appModel.changes
            made.didChange = { changes.invalidate(runId) }
            review = made
            await made.load()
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
    /// In a narrow place (the run's page) the file list sits above the diff, not beside it.
    var compact = false
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            banners
            if compact {
                VStack(spacing: 0) {
                    fileList
                        .frame(height: 240)
                    Divider()
                    ReviewDiffPane(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                HStack(spacing: 0) {
                    fileList
                        .frame(width: 380)
                    Divider()
                    ReviewDiffPane(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            bottomBar
        }
        .background(Color.av.bgWindow)
        .navigationTitle(title)
        .confirmationDialog(
            "Discard these changes?", isPresented: $confirmingDiscard, titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) { Task { await model.discard() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The agent's changes are dropped. Your project stays as it is.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Tokens.Spacing.m) {
            Text(verbatim: model.headerText)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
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
            .background(Color.av.bgCard, in: Capsule())
    }

    // MARK: Banners

    @ViewBuilder private var banners: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let text = model.warningText { note(text, error: false) }
            if let text = model.liveNote { note(text, error: false) }
            if let text = model.filterNote { note(text, error: false) }
            if let text = model.errorText { note(text, error: true) }
            if model.interrupted != nil { interruptedPrompt }
            if let outcome = model.outcome { outcomeView(outcome) }
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(
            .vertical,
            model.warningText == nil && model.errorText == nil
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
                    .accessibilityLabel("Finish the interrupted apply")
                Button("Undo") { Task { await model.resume(.undo) } }
                    .accessibilityLabel("Undo the interrupted apply")
            }
            .disabled(model.isBusy)
            .controlSize(.small)
        }
        .padding(Tokens.Spacing.s)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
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
                        .controlSize(.small)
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
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    // MARK: File list

    private var fileList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Tokens.Spacing.xs, pinnedViews: []) {
                if model.rows.isEmpty && model.isLoaded {
                    Text(model.errorText == nil ? "No changes in this run." : "")
                        .avStyle("body")
                        .foregroundStyle(Color.av.textSecondary)
                        .padding(Tokens.Spacing.m)
                }
                ForEach(model.groups, id: \.group) { entry in
                    groupView(entry.group, entry.rows)
                }
            }
            .padding(Tokens.Spacing.s)
        }
        .accessibilityLabel("Changed files")
    }

    @ViewBuilder
    private func groupView(_ group: ReviewGroup, _ rows: [ChangeRow]) -> some View {
        if group == .ignored {
            DisclosureGroup("\(group.title) (\(rows.count))") {
                ForEach(rows, id: \.change.path) { ReviewRowView(model: model, row: $0) }
            }
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .padding(.top, Tokens.Spacing.s)
        } else {
            Text(group.title)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .padding(.top, Tokens.Spacing.s)
                .accessibilityAddTraits(.isHeader)
            ForEach(rows, id: \.change.path) { ReviewRowView(model: model, row: $0) }
        }
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if model.isBusy { ProgressView().controlSize(.small) }
            Spacer(minLength: 0)
            // The live change set of a running run can be read, not applied or discarded.
            if !model.isLive {
                Button("Discard…") { confirmingDiscard = true }
                    .disabled(!model.canDiscard)
                    .accessibilityLabel("Discard these changes")
            }
            Button("Later", action: onLater)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Decide later")
            if !model.isLive {
                Button(model.applyTitle) { Task { await model.apply() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canApply)
                    .accessibilityLabel(model.applyTitle)
            }
        }
        .padding(Tokens.Spacing.m)
    }
}

/// One row of the list: tick box, letter, path, flags (spec 5.12).
struct ReviewRowView: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow

    var body: some View {
        let path = row.change.path
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                if row.change.flags.contains(.notAppliable) || !ReviewModel.isPending(row) {
                    // No tick box: Aviary never applies this row, or it is decided already.
                    Image(systemName: ReviewModel.isPending(row) ? "minus.circle" : "checkmark")
                        .foregroundStyle(Color.av.textTertiary)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                } else {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isTicked(path) }, set: { _ in model.toggle(path) })
                    )
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(!model.canTick(path) && !model.isTicked(path))
                    .help(
                        model.canTick(path) || model.isTicked(path)
                            ? "Include this file in Apply"
                            : "Protected file: show its diff before ticking it"
                    )
                    .accessibilityLabel("Include \(row.displayPath)")
                }
                Text(verbatim: ReviewModel.letter(row.change.kind))
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(width: 14)
                    .accessibilityLabel(kindWord)
                Text(verbatim: row.displayPath)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let turn = ReviewModel.turnText(row) {
                    Text(verbatim: turn)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                }
                ForEach(
                    row.change.flags.sorted().filter { $0 != .ignored }, id: \.self
                ) { flag in
                    Image(systemName: Self.symbol(flag))
                        .foregroundStyle(Color.av.textSecondary)
                        .help(ReviewModel.tooltip(flag))
                        .accessibilityLabel(ReviewModel.tooltip(flag))
                }
            }
            if model.conflictPaths.contains(path) && ReviewModel.isPending(row) {
                ReviewConflictChoices(model: model, row: row)
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.xs)
        .background(
            model.selectedPath == path ? Color.av.bgRaised : Color.clear,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.card)
        )
        .contentShape(Rectangle())
        .onTapGesture { Task { await model.show(path) } }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show diff") { Task { await model.show(path) } }
    }

    private var kindWord: String {
        switch row.change.kind {
        case .added: "Added"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .modified: "Modified"
        case .modeChanged: "Permissions changed"
        case .typeChanged: "Type changed"
        }
    }

    static func symbol(_ flag: ChangeFlag) -> String {
        switch flag {
        case .protected: "lock.shield"
        case .executableAdded: "terminal"
        case .symlink: "link"
        case .special: "exclamationmark.triangle"
        case .hiddenChars: "eye.slash"
        case .large: "scalemass"
        case .binary: "doc.zipper"
        case .ignored: "nosign"
        case .notAppliable: "slash.circle"
        }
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

/// The diff of the selected file, as plain text.
struct ReviewDiffPane: View {
    let model: ReviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let path = model.selectedPath, let row = model.row(path) {
                Text(verbatim: row.displayPath)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let reason = model.attentionReason(for: row) {
                    Text(verbatim: reason)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.errorWord)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content
            } else {
                Text("Choose a file to see its changes.")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityLabel("Diff")
    }

    @ViewBuilder private var content: some View {
        if let error = model.diffError {
            Text(verbatim: error).avStyle("caption").foregroundStyle(Color.av.errorWord)
        } else if let diff = model.diff {
            if diff.binary {
                Text(verbatim: ReviewDiffText.binary(diff))
                    .avStyle("body").foregroundStyle(Color.av.textSecondary)
            } else if let reason = diff.reason, diff.hunks.isEmpty {
                Text(verbatim: ReviewDiffText.reason(reason))
                    .avStyle("body").foregroundStyle(Color.av.textSecondary)
            } else {
                if diff.truncated {
                    Text("This diff is cut short.")
                        .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                }
                DiffHunksView(diff: diff)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

}

/// The changed lines of one file, as plain text: the Changes tab's diff, and the Memory tab's. A
/// line from the guest or the agent is never read as markup (ruling E11).
struct DiffHunksView: View {
    let diff: FileDiffReply

    var body: some View {
        AvScroll([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
                    Text(verbatim: ReviewDiffText.hunkHeader(hunk))
                        .avStyle("mono").foregroundStyle(Color.av.textTertiary)
                        .padding(.vertical, Tokens.Spacing.xs)
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: ReviewDiffText.line(line))
                            .avStyle("mono")
                            .foregroundStyle(Self.colour(line.op))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel("Changed lines")
    }

    static func colour(_ op: DiffLineOp) -> Color {
        switch op {
        case .added: Color.av.stateRunning
        case .removed: Color.av.stateFailed
        case .context: Color.av.textPrimary
        }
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
        return mark + ReviewText.safe(line.text)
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
