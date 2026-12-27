import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// A tick box with three states, for a file, a folder or a file header. `nil` means there is
/// nothing to tick. A name from the guest is only in the label, as text.
struct ReviewTickBox: View {
    let state: ReviewTickState?
    var enabled = true
    let label: String
    var help = ""
    let action: () -> Void

    var body: some View {
        if let state {
            Button(action: action) {
                Image(systemName: symbol(state))
                    .foregroundStyle(state == .off ? Color.av.textTertiary : Color.av.mark)
                    .frame(width: 18)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.5)
            .help(help)
            .accessibilityLabel(label)
            .accessibilityValue(
                state == .on ? "ticked" : state == .mixed ? "partly ticked" : "not ticked")
        } else {
            Image(systemName: "minus.circle")
                .foregroundStyle(Color.av.textTertiary)
                .frame(width: 18)
                .accessibilityHidden(true)
        }
    }

    private func symbol(_ state: ReviewTickState) -> String {
        switch state {
        case .on: "checkmark.square.fill"
        case .mixed: "minus.square.fill"
        case .off: "square"
        }
    }
}

/// The list of files, as in a merge request's Changes view: a filter field and the tree with a tick
/// box on every folder and file. The only place with ticks.
struct ReviewTreePanel: View {
    @Bindable var model: ReviewModel
    @Environment(\.avStaticLayout) private var staticLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filterField
            if !model.isLoaded {
                LoadingStateView(sentence: "Reading the changed files.", shape: .text(lines: 4))
                    .padding(Tokens.Spacing.m)
                Spacer(minLength: 0)
            } else if model.rows.isEmpty && model.errorText == nil {
                // The place of the diffs says that there are none.
                Spacer(minLength: 0)
            } else {
                tree
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Changed files")
    }

    private var filtering: Bool { !model.filterQuery.trimmingCharacters(in: .whitespaces).isEmpty }

    private var filterField: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.xs) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color.av.textTertiary)
                    .accessibilityHidden(true)
                if staticLayout {
                    // A picture cannot draw a native text field.
                    Text(model.filterQuery.isEmpty ? "Filter files" : model.filterQuery)
                        .avStyle("body")
                        .foregroundStyle(Color.av.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Filter files", text: $model.filterQuery)
                        .textFieldStyle(.plain)
                        .avStyle("body")
                        .accessibilityLabel("Filter the changed files")
                }
                if !model.filterQuery.isEmpty {
                    Button {
                        model.filterQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Color.av.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear the filter")
                }
            }
            .aviaryField()
            if let countText {
                Text(verbatim: countText)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            if let hidden = model.hiddenTickedText {
                DiffNote(hidden, warns: true)
            }
        }
        .padding(Tokens.Spacing.s)
    }

    /// How many files the filter leaves; the head of the view has the number of all of them.
    private var countText: String? {
        let total = model.rows.count
        let shown = model.treeRows.count
        return shown == total ? nil : "\(shown) of \(total) files"
    }

    private var tree: some View {
        let entries = model.treeEntries
        return AvScroll {
            if staticLayout {
                // A picture has no scroll view: keep the top and cut what does not fit.
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 0) { lines(entries) }
                    }
                    .clipped()
            } else {
                LazyVStack(alignment: .leading, spacing: 0) { lines(entries) }
            }
        }
    }

    @ViewBuilder private func lines(_ entries: [ReviewTreeEntry]) -> some View {
        ForEach(entries) { entry in
            if entry.kind == .folder {
                folderLine(entry)
            } else if let path = entry.path, let row = model.row(path) {
                ReviewTreeFileLine(model: model, row: row, name: entry.name, depth: entry.depth)
            }
        }
    }

    private func folderLine(_ entry: ReviewTreeEntry) -> some View {
        let folded = model.collapsedFolders.contains(entry.id) && !filtering
        return HStack(spacing: Tokens.Spacing.xs) {
            Button {
                model.toggleFolderFold(entry.id)
            } label: {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .foregroundStyle(Color.av.textTertiary)
                    .frame(width: 12)
            }
            .buttonStyle(.plain)
            .disabled(filtering)
            .accessibilityLabel(folded ? "Open folder \(entry.name)" : "Fold folder \(entry.name)")
            ReviewTickBox(
                state: model.folderState(below: entry.below),
                label: "Include every file in \(entry.name)",
                help: "Tick or untick every file in this folder"
            ) { model.toggleFolder(below: entry.below) }
            Image(systemName: "folder")
                .foregroundStyle(Color.av.textSecondary)
                .accessibilityHidden(true)
            Text(verbatim: ReviewText.name(entry.name))
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(ReviewText.marked(entry.name))
            Spacer(minLength: 0)
            Text(verbatim: "\(entry.below.count)")
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
        }
        .padding(.leading, ReviewTreeFileLine.indent(entry.depth))
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: 26)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture { model.toggleFolderFold(entry.id) }
        .accessibilityElement(children: .contain)
    }
}

/// One file line of the tree: tick box, kind letter, name. The line counts stand over the diff.
struct ReviewTreeFileLine: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow
    let name: String
    let depth: Int

    static func indent(_ depth: Int) -> CGFloat { CGFloat(min(depth, 8)) * Tokens.Spacing.m }

    var body: some View {
        let path = row.change.path
        HStack(spacing: Tokens.Spacing.xs) {
            ReviewFileTick(model: model, row: row)
            Text(verbatim: ReviewModel.letter(row.change.kind))
                .avStyle("mono")
                .foregroundStyle(DiffFileView.badgeColour(DiffBadge(kind: row.change.kind)))
                .frame(width: 14)
                .accessibilityLabel(ReviewFileText.kindWord(row.change.kind))
            Text(verbatim: ReviewText.name(name))
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(ReviewText.marked(row.displayPath))
            Spacer(minLength: 0)
            if row.change.flags.contains(.protected) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityLabel(ReviewModel.tooltip(.protected))
            }
        }
        .padding(.leading, Self.indent(depth) + Tokens.Spacing.m)
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: 26)
        .clipped()
        .background { Rectangle().fill(model.selectedPath == path ? Color.av.chosen : Color.clear) }
        .contentShape(Rectangle())
        .onTapGesture { model.reveal(path) }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(model.selectedPath == path ? .isSelected : [])
        .accessibilityAction(named: "Show diff") { model.reveal(path) }
    }
}

/// The tick box of one file, in the tree and in the section header. A file that is decided
/// already or that Aviary never applies has no box.
struct ReviewFileTick: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow

    var body: some View {
        let path = row.change.path
        if row.change.flags.contains(.notAppliable) || !ReviewModel.isPending(row) {
            Image(systemName: ReviewModel.isPending(row) ? "minus.circle" : "checkmark")
                .foregroundStyle(Color.av.textTertiary)
                .frame(width: 18)
                .accessibilityHidden(true)
        } else {
            ReviewTickBox(
                state: model.isTicked(path) ? .on : .off,
                enabled: model.canTick(path) || model.isTicked(path),
                label: "Include \(row.displayPath)",
                help: model.canTick(path) || model.isTicked(path)
                    ? "Include this file in Apply"
                    : "Protected file: show its diff before ticking it"
            ) { model.toggle(path) }
        }
    }
}

/// Words for a file's kind.
enum ReviewFileText {
    static func kindWord(_ kind: ChangeKind) -> String {
        switch kind {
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

/// The edge between the tree panel and the column. Drag it to resize the panel.
struct ReviewPanelHandle: View {
    @Binding var width: CGFloat
    /// At most 280: the diff is what the person came for.
    static let range: ClosedRange<CGFloat> = 180...280
    @State private var startWidth: CGFloat?

    var body: some View {
        Rectangle()
            .fill(startWidth == nil ? Color.av.separator : Color.av.mark)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startWidth ?? width
                                startWidth = start
                                width = min(
                                    max(start + value.translation.width, Self.range.lowerBound),
                                    Self.range.upperBound)
                            }
                            .onEnded { _ in startWidth = nil })
            }
            .accessibilityElement()
            .accessibilityLabel("Width of the file list")
            .accessibilityValue("\(Int(width)) points")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 20 : -20
                width = min(max(width + step, Self.range.lowerBound), Self.range.upperBound)
            }
    }
}

/// The right side: the diffs of all files in one scrolling column. Each file is a section with a
/// sticky header; a diff is read when its section comes into view.
struct ReviewDiffColumn: View {
    @Bindable var model: ReviewModel
    @Environment(\.avStaticLayout) private var staticLayout

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                AvScroll {
                    let rows = model.columnRows
                    if staticLayout {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .overlay(alignment: .topLeading) {
                                VStack(alignment: .leading, spacing: 0) {
                                    sections(rows)
                                }
                            }
                            .clipped()
                    } else {
                        LazyVStack(
                            alignment: .leading, spacing: 0,
                            pinnedViews: [.sectionHeaders]
                        ) { sections(rows) }
                    }
                }
                .overlay {
                    if !model.isLoaded {
                        LoadingStateView(
                            sentence: "Reading the changes.", shape: .text(lines: 8)
                        )
                        .padding(Tokens.Spacing.m)
                        .frame(maxHeight: .infinity, alignment: .top)
                    } else if model.columnRows.isEmpty {
                        if model.rows.isEmpty, let error = model.errorText {
                            ProblemStateView(
                                .failed, title: "The changes could not be read", message: error,
                                actionTitle: "Try again", action: { Task { await model.load() } })
                        } else if model.rows.isEmpty {
                            TabEmptyState(
                                symbol: Tokens.Icons.Thing.changes.symbol,
                                title: RunChangesContent.emptyTitle,
                                line: RunChangesTabText.noChanges)
                        } else {
                            ProblemStateView(
                                .nothingFound, title: "No file matches",
                                message: "No name of a changed file holds the words of the filter.",
                                actionTitle: "Clear the filter", action: { model.filterQuery = "" })
                        }
                    }
                }
                .onChange(of: model.scrollTick) { _, _ in
                    if let path = model.selectedPath { proxy.scrollTo(path, anchor: .top) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Diffs")
    }

    @ViewBuilder private func sections(_ rows: [ChangeRow]) -> some View {
        ForEach(rows, id: \.change.path) { row in
            Section {
                if !model.collapsedFiles.contains(row.change.path) {
                    ReviewFileBody(model: model, row: row)
                }
            } header: {
                ReviewFileHeader(model: model, row: row).id(row.change.path)
            }
        }
    }
}

/// The sticky header of a file's section: fold button, kind, the whole name of the file after its
/// folder, on more lines when there is no room, then flags, line counts and "Viewed". Under the
/// name are the app's own words: what happened to the file, whether Apply leaves it out, its turn
/// and its old name. The tick is in the tree.
struct ReviewFileHeader: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow

    /// The folder with its last slash, and the name.
    static func parts(_ path: String) -> (folder: String, name: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        let after = path.index(after: slash)
        return (String(path[..<after]), String(path[after...]))
    }

    private var fullPath: String {
        DiffFileView.pathText(
            DiffFileHeader(
                path: row.displayPath, badge: DiffBadge(kind: row.change.kind),
                oldPath: row.displayOldPath))
    }

    var body: some View {
        let path = row.change.path
        let folded = model.collapsedFiles.contains(path)
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Button {
                model.toggleFileFold(path)
            } label: {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .foregroundStyle(Color.av.textTertiary)
                    .frame(width: 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folded ? "Open \(row.displayPath)" : "Fold \(row.displayPath)")
            Text(verbatim: ReviewModel.letter(row.change.kind))
                .avStyle("mono")
                .foregroundStyle(DiffFileView.badgeColour(DiffBadge(kind: row.change.kind)))
                .accessibilityLabel(ReviewFileText.kindWord(row.change.kind))
            VStack(alignment: .leading, spacing: 0) {
                name
                facts
            }
            .help(fullPath)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(([fullPath] + factWords).joined(separator: ", "))
            Spacer(minLength: 0)
            ForEach(row.change.flags.sorted().filter { $0 != .ignored }, id: \.self) { flag in
                Image(systemName: ReviewFileText.symbol(flag))
                    .foregroundStyle(Color.av.textSecondary)
                    .help(ReviewModel.tooltip(flag))
                    .accessibilityLabel(ReviewModel.tooltip(flag))
            }
            if let diff = model.diffs[path], !diff.binary {
                DiffCounts(hunks: diff.hunks)
            }
            viewedMark(path)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.s)
        .frame(maxWidth: .infinity, minHeight: Tokens.RowHeight.row, alignment: .leading)
        .background {
            Rectangle().fill(model.selectedPath == path ? Color.av.chosen : Color.av.bgCard)
        }
        .overlay(alignment: .bottom) { Divider().overlay(Color.av.separator) }
    }

    /// The most lines a name takes; its middle is cut after that, and the help has all of it.
    static let nameLines = 4

    private var name: some View {
        let path = ReviewText.marked(row.displayPath)
        let parts = Self.parts(path)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                Text(verbatim: ReviewText.inOrder(parts.folder))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                Text(verbatim: ReviewText.inOrder(parts.name))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
            }
            .lineLimit(1)
            .fixedSize()
            Text(verbatim: ReviewText.inOrder(path))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(Self.nameLines)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .clipped()
    }

    private var leftOut: Bool {
        ReviewModel.isPending(row) && !row.change.flags.contains(.notAppliable)
            && !model.isTicked(row.change.path)
    }

    /// The app's own words, each a text of its own: the old name of the file comes last and in
    /// quotation marks, so it can neither look like one of them nor push one away.
    private var facts: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(ReviewFileText.kindWord(row.change.kind)).fixedSize()
            if leftOut { Text("Not ticked").foregroundStyle(Color.av.textPrimary).fixedSize() }
            if let turn = ReviewModel.turnText(row) { Text(verbatim: turn).fixedSize() }
            if let oldName {
                Text(verbatim: oldName).lineLimit(1).truncationMode(.middle)
            }
        }
        .avStyle("caption")
        .foregroundStyle(Color.av.textSecondary)
    }

    private var oldName: String? {
        row.displayOldPath.map { "from " + ReviewText.quoted($0) }
    }

    private var factWords: [String] {
        [
            ReviewFileText.kindWord(row.change.kind), leftOut ? "Not ticked" : nil,
            ReviewModel.turnText(row), oldName,
        ].compactMap { $0 }
    }

    /// A small check button. It marks the file as read; it never ticks or unticks it. Without room
    /// for its word it is the box alone.
    private func viewedMark(_ path: String) -> some View {
        let viewed = model.isViewed(path)
        return Button {
            model.setViewed(path, !viewed)
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Tokens.Spacing.xs) {
                    Image(systemName: viewed ? "checkmark.square" : "square")
                    Text("Viewed").fixedSize()
                }
                Image(systemName: viewed ? "checkmark.square" : "square")
            }
            .avStyle("caption")
            .foregroundStyle(viewed ? Color.av.textPrimary : Color.av.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(viewed ? "Viewed. Mark as not viewed" : "Mark as viewed")
        .accessibilityLabel("Viewed \(row.displayPath)")
        .accessibilityAddTraits(viewed ? .isSelected : [])
    }
}

/// The content of a file's section: the reason it needs a look, the conflict choices, the diff.
struct ReviewFileBody: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow

    var body: some View {
        let path = row.change.path
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(model.attentionReasons(for: row), id: \.self) { DiffNote($0, warns: true) }
            if let permissions = ReviewModel.permissionsText(row) { DiffNote(permissions) }
            if model.conflictPaths.contains(path) && ReviewModel.isPending(row) {
                ReviewConflictChoices(model: model, row: row)
            }
            content(path)
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { Rectangle().fill(Color.av.bgCard) }
        .overlay(alignment: .bottom) { Divider().overlay(Color.av.separator) }
        .task(id: model.diffEpoch) { await model.loadDiff(path) }
    }

    @ViewBuilder private func content(_ path: String) -> some View {
        if let error = model.diffErrors[path] {
            ResultLine(text: "The diff could not be read. \(error)", tone: .failure)
        } else if let diff = model.diffs[path] {
            if diff.binary {
                DiffNote(ReviewDiffText.binary(diff))
            } else if let reason = diff.reason, diff.hunks.isEmpty {
                DiffNote(ReviewDiffText.reason(reason))
            } else if diff.hunks.isEmpty {
                DiffNote(
                    ReviewModel.noLinesText(row.change.kind, diff: diff), warns: diff.truncated)
            } else {
                DiffFileView(
                    header: DiffFileHeader(
                        path: row.displayPath, badge: DiffBadge(kind: row.change.kind),
                        oldPath: row.displayOldPath),
                    diff: diff, embedded: true)
            }
        } else {
            LoadingStateView(sentence: "Reading the diff.", shape: .text(lines: 3))
        }
    }
}
