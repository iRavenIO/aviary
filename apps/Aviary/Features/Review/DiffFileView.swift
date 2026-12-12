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

/// One diff view for Review, Changes, Memory and history (ruling E66): a header with the path, a
/// badge and the line counts, then the hunks with the old and the new line number. A line from
/// the guest or the agent is plain text, never markup (ruling E11).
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
                note(ReviewDiffText.binary(diff))
            } else if let reason = diff.reason, diff.hunks.isEmpty {
                note(ReviewDiffText.reason(reason))
            } else {
                if diff.truncated { note("This diff is cut short.") }
                hunks
            }
        }
        .frame(
            maxWidth: .infinity, maxHeight: embedded ? nil : .infinity, alignment: .topLeading)
    }

    private var headerRow: some View {
        let counts = DiffRows.counts(diff.hunks)
        return HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: Self.badgeText(header.badge))
                .avStyle("caption")
                .foregroundStyle(Self.badgeColour(header.badge))
                .padding(.horizontal, Tokens.Spacing.xs)
                .background(
                    Self.badgeColour(header.badge).opacity(0.15),
                    in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
            Text(verbatim: Self.pathText(header))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Tokens.Spacing.s)
            Text(verbatim: "+\(counts.added)")
                .avStyle("mono").foregroundStyle(Color.av.stateRunning)
            Text(verbatim: "-\(counts.removed)")
                .avStyle("mono").foregroundStyle(Color.av.stateFailed)
        }
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var hunks: AnyView {
        let width = Self.gutterWidth(diff.hunks)
        if embedded {
            return AnyView(
                AvScroll(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) { hunkRows(width: width) }
                }
                .accessibilityLabel("Changed lines"))
        }
        return AnyView(
            AvScroll([.vertical, .horizontal]) {
                // A snapshot draws only the lazy rows it has met, so it gets a plain stack.
                if staticLayout {
                    hunkRows(width: width)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) { hunkRows(width: width) }
                }
            }
            .accessibilityLabel("Changed lines"))
    }

    @ViewBuilder private func hunkRows(width: CGFloat) -> some View {
        ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
            Text(verbatim: ReviewDiffText.hunkHeader(hunk))
                .avStyle("mono").foregroundStyle(Color.av.textTertiary)
                .padding(.vertical, Tokens.Spacing.xs)
            ForEach(Array(DiffRows.rows(for: hunk).enumerated()), id: \.offset) { _, row in
                rowView(row, width: width)
            }
        }
    }

    private func rowView(_ row: DiffRow, width: CGFloat) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            gutter(row.oldNumber, width: width)
            gutter(row.newNumber, width: width)
            Text(verbatim: Self.mark(row.op) + ReviewText.safe(row.text))
                .avStyle("mono")
                .foregroundStyle(Self.colour(row.op))
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Tokens.Spacing.xs)
        .background(Self.tint(row.op))
    }

    private func gutter(_ number: Int?, width: CGFloat) -> some View {
        Text(verbatim: number.map(String.init) ?? "")
            .avStyle("mono")
            .foregroundStyle(Color.av.textTertiary)
            .frame(width: width, alignment: .trailing)
    }

    static func gutterWidth(_ hunks: [DiffHunk]) -> CGFloat {
        var top = 1
        for hunk in hunks {
            top = max(top, hunk.baseStart + hunk.baseLines, hunk.headStart + hunk.headLines)
        }
        return CGFloat(String(top).count) * 8 + 4
    }

    static func pathText(_ header: DiffFileHeader) -> String {
        if let old = header.oldPath { return "\(old) -> \(header.path)" }
        return header.path
    }

    static func badgeText(_ badge: DiffBadge) -> String {
        switch badge {
        case .added: "added"
        case .changed: "changed"
        case .deleted: "deleted"
        case .renamed: "renamed"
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
        case .added: Color.av.stateRunning.opacity(0.14)
        case .removed: Color.av.stateFailed.opacity(0.14)
        case .context: Color.clear
        }
    }
}
