import AviaryKit
import Foundation

/// The sentences of the Review view that keep what is not on screen in view: files that are
/// hidden or not listed, permissions, a diff that is cut. Words only: nothing here changes a tick
/// or what Apply sends.
extension ReviewModel {
    /// The files the daemon counts that this list does not hold.
    public var missingRowsText: String? {
        guard isLoaded, errorText == nil, let summary, summary.total > rows.count else {
            return nil
        }
        return "Only \(rows.count) of \(summary.total) files could be listed. "
            + "Apply writes the ticked files and no other."
    }

    /// Ticked files that the filter field hides: Apply still sends them.
    public var hiddenTickedText: String? {
        guard !filterQuery.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let seen = Set(treeRows.map(\.change.path))
        let hidden = selection.subtracting(seen).count
        guard hidden > 0 else { return nil }
        return hidden == 1
            ? "1 ticked file is hidden. Apply still writes it."
            : "\(hidden) ticked files are hidden. Apply still writes them."
    }

    /// Why Apply waits for the person, when nothing else holds it back.
    public var applyHint: String? {
        guard applyBlockedReason == nil, interrupted == nil, !isBusy, hasPending else { return nil }
        let open = unresolvedConflicts.count
        if open > 0 {
            return open == 1
                ? "Choose what to do with 1 conflict first."
                : "Choose what to do with \(open) conflicts first."
        }
        return selection.isEmpty ? "Tick the files to apply." : nil
    }

    /// The files a Discard drops: those nobody decided yet.
    public var undecidedCount: Int { rows.filter(Self.isPending).count }

    /// The question before a Discard, with the number of files.
    public var discardMessage: String {
        let count = max(undecidedCount, missingRowsText == nil ? 0 : (summary?.total ?? 0))
        let files = count == 1 ? "1 file" : "\(count) files"
        return "The agent's changes to \(files) are dropped. Your project stays as it is."
    }

    /// The head of the view: what the set holds, or that this is not known yet.
    public var titleText: String {
        guard isLoaded else { return "Reading the changes" }
        return summary == nil && errorText != nil ? "Changes" : headerText
    }

    /// The undecided files that need a careful read, in the order of the tree, also those the
    /// filter field hides.
    public var attentionPaths: [String] {
        fileTree(shownRows).compactMap(\.path).filter { path in
            row(path).map { Self.isPending($0) && group(of: $0) == .attention } ?? false
        }
    }

    /// The next file that needs a careful read after the one that is chosen; the first one after
    /// the last.
    public var nextAttention: String? {
        let paths = attentionPaths
        guard let selectedPath, let at = paths.firstIndex(of: selectedPath) else {
            return paths.first
        }
        return paths[(at + 1) % paths.count]
    }

    /// Every reason a flagged file needs a careful read, the weightiest first.
    public func attentionReasons(for row: ChangeRow) -> [String] {
        guard let first = attentionReason(for: row) else { return [] }
        let flags = row.change.flags
        var all = [ReviewText.marked(first)]
        for (flag, text) in Self.flagReasons where flags.contains(flag) && !all.contains(text) {
            all.append(text)
        }
        return all
    }

    /// "Permissions: 644 before, 755 now." when they changed.
    public static func permissionsText(_ row: ChangeRow) -> String? {
        guard let base = row.change.baseMode, let now = row.change.mode, base != now else {
            return nil
        }
        func octal(_ mode: Int) -> String { String(mode & 0o7777, radix: 8) }
        return "Permissions: \(octal(base)) before, \(octal(now)) now."
    }

    /// What stands in the place of lines when a text diff has none.
    public static func noLinesText(_ kind: ChangeKind, diff: FileDiffReply) -> String {
        if diff.truncated { return cutText(diff) }
        switch kind {
        case .renamed: return "Only the name changed. The text is the same."
        case .modeChanged: return "Only the permissions changed. The text is the same."
        case .added where diff.headSize == 0: return "The new file is empty."
        case .deleted where diff.baseSize == 0: return "The deleted file was empty."
        default: return "No changed lines."
        }
    }

    /// A diff the daemon cut: how much is here, and that Apply does not stop there.
    public static func cutText(_ diff: FileDiffReply) -> String {
        let lines = diff.hunks.reduce(0) { $0 + $1.lines.count }
        let size = diff.headSize.map { " (\(Formatting.byteSize($0)))" } ?? ""
        let shown =
            lines == 0
            ? "This diff is too large to show."
            : "This diff is cut: \(lines) \(lines == 1 ? "line is" : "lines are") shown, and there are more."
        return shown + " Apply writes the whole file\(size). Untick it to leave it out."
    }
}
