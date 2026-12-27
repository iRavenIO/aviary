import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Memory page, top to bottom: the title row with Refresh,
/// one line on what a link shares, the open proposals with their diff and Accept and Refuse,
/// the decided ones with Undo, the links with their members and notebook, the link being made,
/// then one card per project with the memory files of each agent. Memory text is written by an
/// agent: every piece of it is shown with `Text(verbatim:)`, never as markdown, a link or
/// attributed text.
struct MemoryPage: View {
    @Environment(\.closedKeys) private var closed
    @Environment(\.serviceReachable) private var serviceReachable
    @State private var model: MemoryPageModel
    @State private var linkToRemove: MemoryLinkLine?

    /// Opens New Run, for the button of the empty page.
    private let newRun: () -> Void

    init(model: MemoryPageModel, newRun: @escaping () -> Void = {}) {
        _model = State(initialValue: model)
        self.newRun = newRun
    }

    static let subtitle =
        "What each agent remembers of a project, and the notebooks that projects share."
    static let linkSentence =
        "A link gives its projects and agents one shared notebook: each of their runs gets a "
        + "read-only copy at start. Nothing enters the notebook until you accept it here."
    static let loadingSentence = "Loading the memory."
    static let emptyTitle = "No memory yet"
    static let emptyMessage =
        "An agent can save what it learns about a project. It appears here when the run ends."

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // An empty page says itself what failed.
        .toast(
            model.staleText
                ?? (serviceReachable && !model.isEmpty ? model.errorText : nil)
        )
        .task { await model.refresh() }
        .confirmationDialog(
            "Remove this link?", isPresented: removing, titleVisibility: .visible,
            presenting: linkToRemove
        ) { link in
            Button("Remove link", role: .destructive) {
                Task { await model.removeLink(link) }
            }
        } message: { link in
            Text(
                verbatim: "The notebook shared by " + link.memberTexts.joined(separator: ", ")
                    + " is deleted and cannot be brought back. Each project keeps its own memory.")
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
            if let lock = closed.off(.memory) { ClosedValue(lock.value, note: lock.by) }
            if let preview = model.preview { MemoryPreviewCard(preview: preview, model: model) }
            if model.isEmpty {
                if !model.hasLoaded {
                    ContentShape(sentence: Self.loadingSentence) { sampleCard }
                } else if let error = model.errorText, serviceReachable {
                    ProblemStateView(
                        .failed, title: "The memory could not be read", message: error,
                        kept: "The memory and the links are kept.", actionTitle: "Try again",
                        busy: model.isLoading
                    ) { Task { await model.refresh() } }
                    .fillsPage()
                } else {
                    EmptyStateView(
                        symbol: Tokens.Icons.Thing.memory.symbol, title: Self.emptyTitle,
                        message: Self.emptyMessage, actionTitle: "New Run", action: newRun
                    )
                    .fillsPage()
                }
                notes(model.generalNotes)
            } else {
                proposals
                links
                if model.isEditingLink, closed.off(.memory) == nil {
                    MemoryLinkEditor(model: model)
                }
                ForEach(model.groups) { group in
                    MemoryProjectCard(group: group, model: model)
                }
                notes(model.generalNotes)
            }
        }
        .pageColumn()
    }

    /// The shape of a project's card while the memory loads; nobody sees its words.
    private var sampleCard: some View {
        SectionCard("project") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    if index > 0 { ListRowLine() }
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text("Agent").avStyle("bodyStrong")
                        Text("memory/MEMORY.md, 2 KB").avStyle("mono")
                    }
                    .foregroundStyle(Color.av.textSecondary)
                    .listRow()
                }
            }
        }
    }

    @ViewBuilder private var proposals: some View {
        if !model.openProposals.isEmpty || !model.decidedProposals.isEmpty {
            SectionCard("Changes to the notebooks") {
                VStack(alignment: .leading, spacing: 0) {
                    if model.openProposals.isEmpty {
                        EmptyNote("No change to a notebook waits for you.")
                            .padding(.bottom, Tokens.Spacing.s)
                    }
                    ForEach(model.openProposals) { line in
                        if line.id != model.openProposals.first?.id { ListRowLine() }
                        // Only the first has the filled button.
                        MemoryProposalView(
                            line: line, model: model,
                            first: line.id == model.openProposals.first?.id
                                && !model.isEditingLink)
                    }
                    ForEach(model.decidedProposals) { line in
                        ListRowLine()
                        MemoryDecidedRow(line: line, model: model)
                    }
                }
            }
        }
    }

    private var links: some View {
        SectionCard("Links") {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: Self.linkSentence)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .readableLine()
                    .padding(.bottom, Tokens.Spacing.s)
                if model.links.isEmpty {
                    EmptyNote("No link yet. Choose two or more agents below with Add to a link.")
                }
                ForEach(model.links) { link in
                    if link.id != model.links.first?.id { ListRowLine() }
                    MemoryLinkRowView(link: link, model: model) { linkToRemove = link }
                }
            }
        }
    }

    @ViewBuilder private func notes(_ notes: [String]) -> some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    NoteLine(text: note)
                }
            }
        }
    }
}

/// One open proposal: the notebook file, where it comes from, the token warning, the diff,
/// and Accept and Refuse.
struct MemoryProposalView: View {
    @Environment(\.closedKeys) private var closed
    let line: MemoryProposalLine
    let model: MemoryPageModel
    var first = false

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(verbatim: line.row.path)
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(line.row.path)
                    Text(verbatim: line.originText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Refuse") { Task { await model.refuse(line) } }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.busyId != nil)
                    .removed(closed.off(.memory) != nil)
                Button("Accept") { Task { await model.accept(line) } }
                    .buttonStyle(
                        // While the question about a secret is open, that is the one to answer.
                        AviaryPillButtonStyle(
                            kind: first && model.tokenConfirmId == nil ? .primary : .secondary,
                            busy: model.busyId == line.id)
                    )
                    .disabled(model.busyId != nil)
                    .removed(closed.off(.memory) != nil)
            }
            if let token = line.tokenText { NoteLine(text: token, kind: .warning) }
            if model.tokenConfirmId == line.id, closed.off(.memory) == nil {
                HStack(spacing: Tokens.Spacing.s) {
                    Text(
                        verbatim:
                            "Accept this text into the notebook even though it may hold a secret?"
                    )
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
        .listRow()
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
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Tokens.Spacing.m)
                    .padding(.vertical, Tokens.Spacing.xs / 2)
                    .background(DiffFileView.tint(Self.operation(line.kind)))
            }
        }
        .padding(.vertical, Tokens.Spacing.s)
        .background(Color.av.well)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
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

    /// The same grounds as the diff of a file in Review; the sign in front says the same.
    static func operation(_ kind: MemoryDiffLine.Kind) -> DiffLineOp {
        switch kind {
        case .same: .context
        case .added: .added
        case .removed: .removed
        }
    }
}

/// An accepted or refused proposal, with Undo.
struct MemoryDecidedRow: View {
    @Environment(\.closedKeys) private var closed
    let line: MemoryProposalLine
    let model: MemoryPageModel

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: line.row.path)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: line.originText)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: Tokens.Spacing.xs) {
                LineIcon(accepted ? "checkmark" : "nosign")
                    .foregroundStyle(accepted ? Color.av.stateRunning : Color.av.textTertiary)
                    .accessibilityHidden(true)
                Text(verbatim: line.stateText)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
            }
            .fixedSize()
            if line.row.state != nil, closed.off(.memory) == nil {
                Button("Undo") { Task { await model.undo(line) } }
                    .buttonStyle(.secondaryPill(busy: model.busyId == line.id))
                    .disabled(model.busyId != nil)
            }
        }
        .listRow()
    }

    private var accepted: Bool { line.row.state == .approved }
}

/// One link: its members, its notebook files with Show, and Change and Remove.
struct MemoryLinkRowView: View {
    @Environment(\.closedKeys) private var closed
    let link: MemoryLinkLine
    let model: MemoryPageModel
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: link.memberTexts.joined(separator: ", "))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Change") { model.edit(link) }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.busyId != nil)
                    .removed(closed.off(.memory) != nil)
                Button("Remove", action: remove)
                    .buttonStyle(.destructivePill(busy: model.busyId == link.id))
                    .disabled(model.busyId != nil)
                    .removed(closed.off(.memory) != nil)
            }
            if link.notebook.isEmpty {
                NoteLine(text: "The shared notebook is empty.")
            }
            ForEach(link.notebook, id: \.path) { file in
                MemoryFileLine(file: file) { Task { await model.open(file, of: link) } }
            }
        }
        .listRow()
    }
}

/// The link being made or changed: the chosen members, and the confirmation of each project a
/// link between projects names.
struct MemoryLinkEditor: View {
    let model: MemoryPageModel

    var body: some View {
        SectionCard(model.editingLinkId == nil ? "New link" : "Change link") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(
                    verbatim: model.selection.isEmpty
                        ? "Choose the agents of the link below."
                        : "Members: "
                            + model.selection.map(model.memberText).joined(separator: ", ")
                )
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                if let pending = model.pendingLink {
                    NoteLine(
                        text: "This link shares memory between projects: memory of one can reach "
                            + "the others. Confirm each project.", kind: .warning)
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
                        }
                        .toggleStyle(.aviaryRow)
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
    @Environment(\.closedKeys) private var closed
    let group: MemoryProjectGroup
    let model: MemoryPageModel

    var body: some View {
        SectionCard(group.projectName) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(group.agents) { line in
                    if line.id != group.agents.first?.id { ListRowLine() }
                    MemoryAgentRowView(line: line, model: model)
                }
            }
        } accessory: {
            Button(model.isSelected(group.everyAgent) ? "Every agent added" : "Add every agent") {
                model.toggle(group.everyAgent)
            }
            .buttonStyle(
                AviaryPillButtonStyle(
                    kind: .secondary, selected: model.isSelected(group.everyAgent))
            )
            .fixedSize()
            .accessibilityLabel(Text(verbatim: "Add every agent of \(group.projectName) to a link"))
            .removed(closed.off(.memory) != nil)
        }
    }
}

/// One agent of a project: its id, when its state was saved, its files, its notes, and Add to
/// a link.
struct MemoryAgentRowView: View {
    @Environment(\.closedKeys) private var closed
    let line: MemoryAgentLine
    let model: MemoryPageModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(verbatim: RunsRowMapper.agentName(line.agentId))
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                    Text(verbatim: facts)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(model.isSelected(line.member) ? "Added" : "Add to a link") {
                    model.toggle(line.member)
                }
                .buttonStyle(
                    AviaryPillButtonStyle(kind: .secondary, selected: model.isSelected(line.member))
                )
                .fixedSize()
                .removed(closed.off(.memory) != nil)
            }
            ForEach(line.files, id: \.path) { file in
                MemoryFileLine(file: file) { Task { await model.open(file, of: line) } }
            }
            ForEach(Array(line.notes.enumerated()), id: \.offset) { _, note in
                NoteLine(text: note, kind: .warning)
            }
        }
        .listRow()
    }

    /// When the state was saved, in how many links the agent is, and that it has no file.
    private var facts: String {
        var parts = [line.savedText]
        if !line.linkIds.isEmpty {
            parts.append(line.linkIds.count == 1 ? "In 1 link" : "In \(line.linkIds.count) links")
        }
        if line.files.isEmpty { parts.append("No memory files") }
        return parts.filter { !$0.isEmpty }.joined(separator: " \(RunNaming.separator) ")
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
                .help(file.path)
            Text(verbatim: MemoryPageModel.size(file.sizeBytes))
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize()
            Spacer(minLength: Tokens.Spacing.s)
            Button("Show", action: show)
                .buttonStyle(.quietPill)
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
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(verbatim: preview.path + ", " + preview.sizeText)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if preview.truncated {
                    NoteLine(
                        text: "The file is longer; only its start is shown.", kind: .warning)
                }
                Text(verbatim: preview.text.isEmpty ? "The file is empty." : preview.text)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Tokens.Spacing.m)
                    .background(
                        Color.av.well,
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
            }
        } accessory: {
            Button("Close") { model.closePreview() }
                .buttonStyle(.secondaryPill)
        }
    }
}
