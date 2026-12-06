import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Memory page (point 20, task K8; design C72), top to bottom: the title row with Refresh,
/// one line on what a link shares, the open proposals with their diff and Accept and Refuse,
/// the decided ones with Undo, the links with their members and notebook, the link being made,
/// then one card per project with the memory files of each agent. Memory text is written by an
/// agent: every piece of it is shown with `Text(verbatim:)`, never as markdown, a link or
/// attributed text.
struct MemoryPage: View {
    @Environment(\.serviceReachable) private var serviceReachable
    @State private var model: MemoryPageModel
    @State private var linkToRemove: MemoryLinkLine?

    init(model: MemoryPageModel) {
        _model = State(initialValue: model)
    }

    static let subtitle =
        "The memory each agent keeps per project, the links between projects, and the changes "
        + "runs offer to a shared notebook."
    static let linkSentence =
        "A link gives its projects and agents one shared notebook: each of their runs gets a "
        + "read-only copy at start. Nothing enters the notebook until you accept it here."
    static let loadingSentence = "Loading the memory."
    static let emptyTitle = "No memory yet"
    static let emptyMessage =
        "No project has saved agent memory yet. It appears here after a run of a project ends."

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await model.refresh() }
        .confirmationDialog(
            "Remove this link?", isPresented: removing, titleVisibility: .visible,
            presenting: linkToRemove
        ) { link in
            Button("Remove the link and its notebook", role: .destructive) {
                Task { await model.removeLink(link) }
            }
        } message: { link in
            Text(
                verbatim: "The notebook shared by " + link.memberTexts.joined(separator: ", ")
                    + " is deleted. Each project keeps its own memory.")
        }
    }

    private var removing: Binding<Bool> {
        Binding(get: { linkToRemove != nil }, set: { if !$0 { linkToRemove = nil } })
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Memory", subtitle: Self.subtitle) {
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoading))
                    .disabled(model.isLoading)
            }
            .padding(.bottom, Tokens.Spacing.s)
            Text(verbatim: Self.linkSentence)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let stale = model.staleText {
                ResultLine(text: stale, tone: .failure)
            }
            if serviceReachable, let error = model.errorText {
                ResultLine(text: error, tone: .failure)
            }
            if let preview = model.preview { MemoryPreviewCard(preview: preview, model: model) }
            if model.isEmpty {
                if model.isLoading || !model.hasLoaded {
                    LoadingStateView(sentence: Self.loadingSentence)
                } else if model.errorText == nil || !serviceReachable {
                    EmptyStateView(
                        symbol: "brain", tint: .amber, title: Self.emptyTitle,
                        message: Self.emptyMessage)
                }
                notes(model.generalNotes)
            } else {
                proposals
                links
                if model.isEditingLink { MemoryLinkEditor(model: model) }
                ForEach(model.groups) { group in
                    MemoryProjectCard(group: group, model: model)
                }
                notes(model.generalNotes)
            }
        }
        .pageColumn()
    }

    @ViewBuilder private var proposals: some View {
        if !model.openProposals.isEmpty || !model.decidedProposals.isEmpty {
            SectionCard("Proposals") {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    if model.openProposals.isEmpty {
                        EmptyNote("No proposal waits for review.")
                    }
                    ForEach(model.openProposals) { line in
                        MemoryProposalView(line: line, model: model)
                    }
                    ForEach(model.decidedProposals) { line in
                        MemoryDecidedRow(line: line, model: model)
                    }
                }
            }
        }
    }

    private var links: some View {
        SectionCard("Links") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                if model.links.isEmpty {
                    EmptyNote(
                        "No link yet. Choose two or more agents below with Add to a link.")
                }
                ForEach(model.links) { link in
                    MemoryLinkRowView(link: link, model: model) { linkToRemove = link }
                }
            }
        }
    }

    @ViewBuilder private func notes(_ notes: [String]) -> some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Text(verbatim: note)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// One open proposal: the notebook file, where it comes from, the token warning, the diff,
/// and Accept and Refuse.
struct MemoryProposalView: View {
    let line: MemoryProposalLine
    let model: MemoryPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: line.row.path)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Tokens.Spacing.s)
                Button("Refuse") { Task { await model.refuse(line) } }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.busyId != nil)
                Button("Accept") { Task { await model.accept(line) } }
                    .buttonStyle(.primaryPill(busy: model.busyId == line.id))
                    .disabled(model.busyId != nil)
            }
            Text(verbatim: line.originText)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if let token = line.tokenText {
                Text(verbatim: token)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.degraded)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.tokenConfirmId == line.id {
                HStack(spacing: Tokens.Spacing.s) {
                    Text(
                        verbatim:
                            "Accept this text into the notebook even though it may hold a secret?"
                    )
                    .avStyle("caption")
                    .foregroundStyle(Color.av.errorWord)
                    .fixedSize(horizontal: false, vertical: true)
                    Button("Cancel") { model.cancelTokenConfirm() }
                        .buttonStyle(.secondaryPill)
                    Button("Accept anyway") {
                        Task { await model.accept(line, confirmTokenLike: true) }
                    }
                    .buttonStyle(.destructivePill)
                }
            }
            MemoryDiffView(lines: line.diff)
        }
        .rowCardFrame(interactive: false)
    }
}

/// The diff of a proposal, one line of plain text a row.
struct MemoryDiffView: View {
    let lines: [MemoryDiffLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if lines.isEmpty {
                EmptyNote("The proposal changes nothing.")
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: Self.mark(line.kind) + line.text)
                    .avStyle("mono")
                    .foregroundStyle(Self.colour(line.kind))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(Tokens.Spacing.s)
        .background(Color.av.bgRaised, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Changes of the notebook file")
    }

    static func mark(_ kind: MemoryDiffLine.Kind) -> String {
        switch kind {
        case .same: "  "
        case .added: "+ "
        case .removed: "- "
        }
    }

    static func colour(_ kind: MemoryDiffLine.Kind) -> Color {
        switch kind {
        case .same: Color.av.textSecondary
        case .added: Color.av.stateCompleted
        case .removed: Color.av.stateFailed
        }
    }
}

/// An accepted or refused proposal, with Undo.
struct MemoryDecidedRow: View {
    let line: MemoryProposalLine
    let model: MemoryPageModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Text(verbatim: line.stateText)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
            Text(verbatim: line.row.path)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: line.originText)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .lineLimit(1)
            Spacer(minLength: Tokens.Spacing.s)
            if line.row.state != nil {
                Button("Undo") { Task { await model.undo(line) } }
                    .buttonStyle(.secondaryPill(busy: model.busyId == line.id))
                    .disabled(model.busyId != nil)
            }
        }
        .rowCardFrame(interactive: false)
    }
}

/// One link: its members, its notebook files with Show, and Change and Remove.
struct MemoryLinkRowView: View {
    let link: MemoryLinkLine
    let model: MemoryPageModel
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: link.memberTexts.joined(separator: ", "))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Tokens.Spacing.s)
                Button("Change") { model.edit(link) }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.busyId != nil)
                Button("Remove", action: remove)
                    .buttonStyle(.destructivePill(busy: model.busyId == link.id))
                    .disabled(model.busyId != nil)
            }
            if link.notebook.isEmpty {
                Text(verbatim: "The shared notebook is empty.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
            ForEach(link.notebook, id: \.path) { file in
                MemoryFileLine(file: file) { Task { await model.open(file, of: link) } }
            }
        }
        .rowCardFrame(interactive: false)
    }
}

/// The link being made or changed: the chosen members, and the confirmation of each project a
/// link between projects names.
struct MemoryLinkEditor: View {
    let model: MemoryPageModel

    var body: some View {
        SectionCard(model.editingLinkId == nil ? "New link" : "Change link") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(
                    verbatim: model.selection.isEmpty
                        ? "Choose the agents of the link below."
                        : "Members: "
                            + model.selection.map(model.memberText).joined(separator: ", ")
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                if let pending = model.pendingLink {
                    Text(
                        verbatim:
                            "This link shares memory between projects: memory of one can reach the "
                            + "others. Confirm each project."
                    )
                    .avStyle("caption")
                    .foregroundStyle(Color.av.degraded)
                    .fixedSize(horizontal: false, vertical: true)
                    ForEach(pending.projects, id: \.self) { root in
                        Toggle(
                            isOn: Binding(
                                get: { model.pendingLink?.confirmed.contains(root) ?? false },
                                set: { model.confirm(project: root, $0) })
                        ) {
                            Text(
                                verbatim:
                                    "Share memory with \(pending.projectNames[root] ?? root) (\(root))"
                            )
                            .avStyle("caption")
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                HStack(spacing: Tokens.Spacing.s) {
                    Spacer()
                    Button("Cancel") { model.cancelLinkEdit() }
                        .buttonStyle(.secondaryPill)
                    if let pending = model.pendingLink {
                        Button("Make the link") { Task { await model.sendPendingLink() } }
                            .buttonStyle(.primaryPill(busy: model.busyId != nil))
                            .disabled(!pending.allConfirmed || model.busyId != nil)
                    } else {
                        Button("Save the link") { Task { await model.saveLink() } }
                            .buttonStyle(.primaryPill(busy: model.busyId != nil))
                            .disabled(model.selection.count < 2 || model.busyId != nil)
                    }
                }
            }
        }
    }
}

/// One project: a row per agent with its memory files, and the choice of every agent of the
/// project for a link.
struct MemoryProjectCard: View {
    let group: MemoryProjectGroup
    let model: MemoryPageModel

    var body: some View {
        SectionCard(group.projectName) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(group.agents) { line in
                    MemoryAgentRowView(line: line, model: model)
                }
            }
        } accessory: {
            Button(model.isSelected(group.everyAgent) ? "Every agent added" : "Add every agent") {
                model.toggle(group.everyAgent)
            }
            .buttonStyle(.chip(selected: model.isSelected(group.everyAgent)))
            .accessibilityLabel(Text(verbatim: "Add every agent of \(group.projectName) to a link"))
        }
    }
}

/// One agent of a project: its id, when its state was saved, its files, its notes, and Add to
/// a link.
struct MemoryAgentRowView: View {
    let line: MemoryAgentLine
    let model: MemoryPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: line.agentId)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                Text(verbatim: line.savedText)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                if !line.linkIds.isEmpty {
                    Text(
                        verbatim: line.linkIds.count == 1
                            ? "In 1 link" : "In \(line.linkIds.count) links"
                    )
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                }
                Spacer(minLength: Tokens.Spacing.s)
                Button(model.isSelected(line.member) ? "Added" : "Add to a link") {
                    model.toggle(line.member)
                }
                .buttonStyle(.chip(selected: model.isSelected(line.member)))
            }
            if line.files.isEmpty {
                Text(verbatim: "No memory files.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            }
            ForEach(line.files, id: \.path) { file in
                MemoryFileLine(file: file) { Task { await model.open(file, of: line) } }
            }
            ForEach(Array(line.notes.enumerated()), id: \.offset) { _, note in
                Text(verbatim: note)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.relaxed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .rowCardFrame(interactive: false)
    }
}

/// A memory or notebook file: its path, its size and Show.
struct MemoryFileLine: View {
    let file: MemoryFileRow
    let show: () -> Void

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: file.path)
                .avStyle("mono")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: MemoryPageModel.size(file.sizeBytes))
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
            Spacer(minLength: Tokens.Spacing.s)
            Button("Show", action: show)
                .buttonStyle(.chip)
                .accessibilityLabel(Text(verbatim: "Show " + file.path))
        }
    }
}

/// The text of one file, as plain text, with Close.
struct MemoryPreviewCard: View {
    let preview: MemoryPreview
    let model: MemoryPageModel

    var body: some View {
        SectionCard(preview.title) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: preview.path + ", " + preview.sizeText)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if preview.truncated {
                    Text(verbatim: "The file is longer; only its start is shown.")
                        .avStyle("caption")
                        .foregroundStyle(Color.av.degraded)
                }
                Text(verbatim: preview.text.isEmpty ? "The file is empty." : preview.text)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Tokens.Spacing.s)
                    .background(Color.av.bgRaised, in: RoundedRectangle(cornerRadius: 6))
            }
        } accessory: {
            Button("Close") { model.closePreview() }
                .buttonStyle(.secondaryPill)
        }
    }
}
