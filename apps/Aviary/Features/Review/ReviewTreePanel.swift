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
                    .foregroundStyle(state == .off ? Color.av.textTertiary : Color.av.accent)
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

/// The left panel of the Review window, as in a merge request's Changes view: a filter field, the
/// count of files, and the tree with a tick box on every folder and file.
struct ReviewTreePanel: View {
    @Bindable var model: ReviewModel
    @Environment(\.avStaticLayout) private var staticLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            filterField
            Divider()
            if !model.isLoaded {
                LoadingStateView(sentence: "Reading the changed files.")
                    .padding(Tokens.Spacing.m)
                Spacer(minLength: 0)
            } else if model.rows.isEmpty && model.errorText == nil {
                EmptyStateView(
                    symbol: "doc.text.magnifyingglass", tint: .violet,
                    title: "Changed files", message: "No changes in this run.")
            } else {
                tree
            }
        }
        .background(Color.av.bgWindow)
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
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .background(
                Color.av.bgRaised, in: RoundedRectangle(cornerRadius: Tokens.Radius.row))
            Text(verbatim: countText)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .accessibilityLabel("Files: \(countText)")
        }
        .padding(Tokens.Spacing.s)
    }

    private var countText: String {
        let total = model.rows.count
        let shown = model.treeRows.count
        let files = shown == 1 ? "1 file" : "\(shown) files"
        let head = shown == total ? files : "\(shown) of \(total) files"
        return model.isLoaded && total > 0 ? head + " · " + model.viewedText : head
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
        .overlay {
            if entries.isEmpty && filtering {
                Text("No file matches.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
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
            Text(verbatim: entry.name)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Text(verbatim: "\(entry.below.count)")
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
        }
        .padding(.leading, ReviewTreeFileLine.indent(entry.depth))
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: 26)
        .contentShape(Rectangle())
        .onTapGesture { model.toggleFolderFold(entry.id) }
        .accessibilityElement(children: .contain)
    }
}

/// One file line of the tree: tick box, kind letter, name, line counts once the diff is read.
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
            Text(verbatim: name)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.displayPath)
            Spacer(minLength: 0)
            if row.change.flags.contains(.protected) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityLabel(ReviewModel.tooltip(.protected))
            }
            if let diff = model.diffs[path], !diff.binary {
                let counts = DiffRows.counts(diff.hunks)
                Text(verbatim: "+\(counts.added)")
                    .avStyle("caption").foregroundStyle(Color.av.stateRunning)
                Text(verbatim: "-\(counts.removed)")
                    .avStyle("caption").foregroundStyle(Color.av.stateFailed)
            }
        }
        .padding(.leading, Self.indent(depth) + Tokens.Spacing.m)
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: 26)
        .background(
            model.selectedPath == path ? Color.av.accent.opacity(0.16) : Color.clear
        )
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
    static let range: ClosedRange<CGFloat> = 180...520
    @State private var startWidth: CGFloat?

    var body: some View {
        Rectangle()
            .fill(Color.av.separator)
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
    @Binding var panelShown: Bool
    @Environment(\.avStaticLayout) private var staticLayout

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            ScrollViewReader { proxy in
                AvScroll {
                    let rows = model.columnRows
                    if staticLayout {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .overlay(alignment: .topLeading) {
                                VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                                    sections(rows)
                                }
                            }
                            .clipped()
                    } else {
                        LazyVStack(
                            alignment: .leading, spacing: Tokens.Spacing.m,
                            pinnedViews: [.sectionHeaders]
                        ) { sections(rows) }
                    }
                }
                .overlay {
                    if model.isLoaded && model.columnRows.isEmpty {
                        Text(model.rows.isEmpty ? "No changes in this run." : "No file matches.")
                            .avStyle("body")
                            .foregroundStyle(Color.av.textSecondary)
                    }
                }
                .onChange(of: model.scrollTick) { _, _ in
                    if let path = model.selectedPath { proxy.scrollTo(path, anchor: .top) }
                }
            }
        }
        .accessibilityLabel("Diffs")
    }

    private var topBar: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Button {
                panelShown.toggle()
            } label: {
                Image(systemName: "sidebar.left")
                    .foregroundStyle(Color.av.textSecondary)
            }
            .buttonStyle(.plain)
            .help(panelShown ? "Hide the file list" : "Show the file list")
            .accessibilityLabel(panelShown ? "Hide the file list" : "Show the file list")
            Text(verbatim: model.treeRows.count == 1 ? "1 file" : "\(model.treeRows.count) files")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.xs)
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

/// The sticky header of a file's section: fold button, tick, kind, path, flags, line counts,
/// "Viewed".
struct ReviewFileHeader: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow

    var body: some View {
        let path = row.change.path
        let folded = model.collapsedFiles.contains(path)
        HStack(spacing: Tokens.Spacing.s) {
            Button {
                model.toggleFileFold(path)
            } label: {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .foregroundStyle(Color.av.textTertiary)
                    .frame(width: 12)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folded ? "Open \(row.displayPath)" : "Fold \(row.displayPath)")
            ReviewFileTick(model: model, row: row)
            Text(verbatim: ReviewModel.letter(row.change.kind))
                .avStyle("mono")
                .foregroundStyle(DiffFileView.badgeColour(DiffBadge(kind: row.change.kind)))
                .accessibilityLabel(ReviewFileText.kindWord(row.change.kind))
            Text(
                verbatim: DiffFileView.pathText(
                    DiffFileHeader(
                        path: row.displayPath, badge: DiffBadge(kind: row.change.kind),
                        oldPath: row.displayOldPath))
            )
            .avStyle("bodyStrong")
            .foregroundStyle(Color.av.textPrimary)
            .lineLimit(1)
            .truncationMode(.middle)
            if let turn = ReviewModel.turnText(row) {
                Text(verbatim: turn).avStyle("caption").foregroundStyle(Color.av.textTertiary)
            }
            ForEach(row.change.flags.sorted().filter { $0 != .ignored }, id: \.self) { flag in
                Image(systemName: ReviewFileText.symbol(flag))
                    .foregroundStyle(Color.av.textSecondary)
                    .help(ReviewModel.tooltip(flag))
                    .accessibilityLabel(ReviewModel.tooltip(flag))
            }
            Spacer(minLength: Tokens.Spacing.s)
            if let diff = model.diffs[path], !diff.binary {
                let counts = DiffRows.counts(diff.hunks)
                Text(verbatim: "+\(counts.added)")
                    .avStyle("mono").foregroundStyle(Color.av.stateRunning)
                Text(verbatim: "-\(counts.removed)")
                    .avStyle("mono").foregroundStyle(Color.av.stateFailed)
            }
            viewedMark(path)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.av.bgRaised)
        .overlay(alignment: .leading) {
            if model.selectedPath == path {
                Rectangle().fill(Color.av.accent).frame(width: 3)
            }
        }
        .overlay(alignment: .bottom) { Divider() }
    }

    /// A small check button. It marks the file as read; it never ticks or unticks it.
    private func viewedMark(_ path: String) -> some View {
        let viewed = model.isViewed(path)
        return Button {
            model.setViewed(path, !viewed)
        } label: {
            HStack(spacing: Tokens.Spacing.xs) {
                Image(systemName: viewed ? "checkmark.square.fill" : "square")
                Text("Viewed")
            }
            .avStyle("caption")
            .foregroundStyle(viewed ? Color.av.accent : Color.av.textTertiary)
        }
        .buttonStyle(.plain)
        .help(viewed ? "Mark as not viewed" : "Mark as viewed")
        .accessibilityLabel("Viewed \(row.displayPath)")
        .accessibilityAddTraits(viewed ? .isSelected : [])
    }
}

/// The content of a file's section: the reason it needs a look, the conflict choices, the diff.
struct ReviewFileBody: View {
    @Bindable var model: ReviewModel
    let row: ChangeRow
    @Environment(\.avStaticLayout) private var staticLayout

    var body: some View {
        let path = row.change.path
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let reason = model.attentionReason(for: row) {
                Text(verbatim: reason)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.errorWord)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.conflictPaths.contains(path) && ReviewModel.isPending(row) {
                ReviewConflictChoices(model: model, row: row)
            }
            content(path)
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.av.bgCard)
        .task(id: model.diffEpoch) { await model.loadDiff(path) }
    }

    @ViewBuilder private func content(_ path: String) -> some View {
        if let error = model.diffErrors[path] {
            Text(verbatim: error).avStyle("caption").foregroundStyle(Color.av.errorWord)
        } else if let diff = model.diffs[path] {
            if diff.binary {
                Text(verbatim: ReviewDiffText.binary(diff))
                    .avStyle("body").foregroundStyle(Color.av.textSecondary)
            } else if let reason = diff.reason, diff.hunks.isEmpty {
                Text(verbatim: ReviewDiffText.reason(reason))
                    .avStyle("body").foregroundStyle(Color.av.textSecondary)
            } else if diff.hunks.isEmpty {
                Text("No changed lines.")
                    .avStyle("body").foregroundStyle(Color.av.textSecondary)
            } else {
                DiffFileView(
                    header: DiffFileHeader(
                        path: row.displayPath, badge: DiffBadge(kind: row.change.kind),
                        oldPath: row.displayOldPath),
                    diff: diff, embedded: true)
            }
        } else {
            Group {
                if staticLayout {
                    Text("Reading the diff.").avStyle("body").foregroundStyle(
                        Color.av.textSecondary)
                } else {
                    LoadingStateView(sentence: "Reading the diff.")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 40)
        }
    }
}
