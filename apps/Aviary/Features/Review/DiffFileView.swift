import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// What the header of a diff says about the file.
struct DiffFileHeader: Equatable {
    var path: String
    var badge: DiffBadge
    var oldPath: String?
}

/// "+3 -1" of a diff, right of its name. A side without lines is left out.
struct DiffCounts: View {
    let hunks: [DiffHunk]

    var body: some View {
        let counts = DiffRows.counts(hunks)
        HStack(spacing: Tokens.Spacing.xs) {
            if counts.added > 0 {
                Text(verbatim: "+\(counts.added)").foregroundStyle(Color.av.stateRunning)
            }
            if counts.removed > 0 {
                Text(verbatim: "\u{2212}\(counts.removed)").foregroundStyle(Color.av.stateFailed)
            }
        }
        .avStyle("mono")
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .help("\(counts.added) lines added, \(counts.removed) removed")
        .accessibilityLabel("\(counts.added) lines added, \(counts.removed) removed")
    }
}

/// One diff view for Review, Changes, Memory and history: a header with the path, a
/// badge and the line counts, then the hunks with the old and the new line number. A line from
/// the guest or the agent is plain text, never markup. A long line goes on below, so
/// nothing a change does stands outside the view.
struct DiffFileView: View {
    let header: DiffFileHeader
    let diff: FileDiffReply
    /// Inside the Review column: no header (the section has its own) and no vertical scroll of
    /// its own, so the column's scroll view is the only one.
    var embedded = false
    @Environment(\.avStaticLayout) private var staticLayout

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            if !embedded { headerRow }
            if diff.binary {
                DiffNote(ReviewDiffText.binary(diff))
            } else if let reason = diff.reason, diff.hunks.isEmpty {
                DiffNote(ReviewDiffText.reason(reason))
            } else {
                if diff.truncated { DiffNote(ReviewModel.cutText(diff), warns: true) }
                hunks
            }
        }
        .frame(
            maxWidth: .infinity, maxHeight: embedded ? nil : .infinity, alignment: .topLeading
        )
    }

    private var headerRow: some View {
        HStack(spacing: Tokens.Spacing.s) {
            StateBadge(
                Self.badgeText(header.badge), tone: Self.badgeColour(header.badge),
                symbol: Self.badgeSymbol(header.badge))
            Text(verbatim: Self.pathText(header))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Self.pathText(header))
            Spacer(minLength: Tokens.Spacing.s)
            DiffCounts(hunks: diff.hunks)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var hunks: some View {
        let width = Self.gutterWidth(diff.hunks)
        Group {
            if embedded {
                stack(width)
            } else {
                AvScroll { stack(width) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Changed lines")
    }

    /// Only the lines on screen are made. A snapshot draws the lazy rows it has met and no more, so
    /// it gets a plain stack.
    @ViewBuilder private func stack(_ width: CGFloat) -> some View {
        if staticLayout {
            VStack(alignment: .leading, spacing: 0) { hunkRows(width: width) }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) { hunkRows(width: width) }
        }
    }

    @ViewBuilder private func hunkRows(width: CGFloat) -> some View {
        ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
            Text(verbatim: ReviewDiffText.hunkHeader(hunk))
                .avStyle("mono").foregroundStyle(Color.av.textTertiary)
                .padding(.vertical, Tokens.Spacing.xs)
                .padding(.horizontal, Tokens.Spacing.s)
            ForEach(Array(DiffRows.rows(for: hunk).enumerated()), id: \.offset) { _, row in
                DiffLineView(row: row, gutter: width)
            }
        }
    }

    static func gutterWidth(_ hunks: [DiffHunk]) -> CGFloat {
        var top = 1
        for hunk in hunks {
            top = max(top, hunk.baseStart + hunk.baseLines, hunk.headStart + hunk.headLines)
        }
        return CGFloat(String(top).count) * 8 + 4
    }

    static func pathText(_ header: DiffFileHeader) -> String {
        guard let old = header.oldPath else { return ReviewText.name(header.path) }
        return ReviewText.quoted(old) + " renamed to " + ReviewText.quoted(header.path)
    }

    static func badgeText(_ badge: DiffBadge) -> String {
        switch badge {
        case .added: "Added"
        case .changed: "Changed"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        }
    }

    static func badgeSymbol(_ badge: DiffBadge) -> String {
        switch badge {
        case .added: "plus"
        case .changed: "pencil"
        case .deleted: "minus"
        case .renamed: "arrow.right"
        }
    }

    static func badgeColour(_ badge: DiffBadge) -> Color {
        switch badge {
        case .added: Color.av.stateRunning
        case .deleted: Color.av.stateFailed
        case .changed, .renamed: Color.av.textSecondary
        }
    }

    static func mark(_ op: DiffLineOp) -> String {
        switch op {
        case .added: "+"
        case .removed: "-"
        case .context: " "
        }
    }

    static func colour(_ op: DiffLineOp) -> Color {
        switch op {
        case .added: Color.av.stateRunning
        case .removed: Color.av.stateFailed
        case .context: Color.av.textPrimary
        }
    }

    static func tint(_ op: DiffLineOp) -> Color {
        switch op {
        case .added: Color.av.stateRunning.opacity(0.1)
        case .removed: Color.av.stateFailed.opacity(0.1)
        case .context: Color.clear
        }
    }
}

/// A sentence in the place of a diff, with the sign of a warning where it matters for the choice.
struct DiffNote: View {
    let text: String
    let warns: Bool

    init(_ text: String, warns: Bool = false) {
        self.text = text
        self.warns = warns
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
            Image(systemName: (warns ? Tokens.Icons.State.warning : .info).symbol)
                .foregroundStyle(warns ? Color.av.relaxed : Color.av.textTertiary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .foregroundStyle(warns ? Color.av.textPrimary : Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .avStyle("body")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(warns ? "Warning: \(text)" : text)
    }
}

/// One line of a diff: the two numbers, the sign in a column of its own, the text. The sign is not
/// part of the text, so no line can write one, nor turn its order round.
struct DiffLineView: View {
    let row: DiffRow
    let gutter: CGFloat
    /// How many code points are drawn; more on request, so one endless line cannot hold the view.
    @State private var limit = Self.firstPart
    static let firstPart = 2_000
    static let nextPart = 20_000

    var body: some View {
        let part = DiffRows.cut(row.text, limit: limit)
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            number(row.oldNumber)
            number(row.newNumber)
            Text(verbatim: DiffFileView.mark(row.op))
                .avStyle("mono")
                .foregroundStyle(DiffFileView.colour(row.op))
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: ReviewText.inOrder(ReviewText.safe(part.shown)))
                    .avStyle("mono")
                    .foregroundStyle(DiffFileView.colour(row.op))
                    .fixedSize(horizontal: false, vertical: true)
                if part.left > 0 {
                    Button("Show more of this line (\(part.left) characters left)") {
                        limit += Self.nextPart
                    }
                    .buttonStyle(.quietPill)
                }
                if let ending = row.ending {
                    Label(ending, systemImage: "return")
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .background { Rectangle().fill(DiffFileView.tint(row.op)) }
        // Letters with piles of marks must not reach over the lines beside them.
        .clipped()
        .accessibilityElement(children: part.left > 0 ? .contain : .ignore)
        .accessibilityLabel(Self.spoken(row, shown: part.shown))
    }

    private func number(_ number: Int?) -> some View {
        Text(verbatim: number.map(String.init) ?? "")
            .avStyle("mono")
            .foregroundStyle(Color.av.textTertiary)
            .frame(width: gutter, alignment: .trailing)
    }

    static func spoken(_ row: DiffRow, shown: String) -> String {
        let number = (row.newNumber ?? row.oldNumber).map(String.init) ?? ""
        let word =
            switch row.op {
            case .added: "Added line"
            case .removed: "Removed line"
            case .context: "Line"
            }
        return ["\(word) \(number): \(ReviewText.safe(shown))", row.ending]
            .compactMap { $0 }.joined(separator: ", ")
    }
}
