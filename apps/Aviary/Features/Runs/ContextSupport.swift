import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

// What the Context tab and the panel at the right of a run share: the dot of a part, the row of a
// part with its numbers, and a row that takes a click.

/// The dot beside the name of a part, in the colour the part has in the bar or the chart. Nil is
/// the free space.
struct ContextPartDot: View {
    let part: DataPart?

    var body: some View {
        MeterDot(part)
            // The circle stands on the line of the text.
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
    }
}

/// One number of a `ContextPartLine`. Its column has one width in every row, so the numbers stand
/// under each other and none moves its neighbour.
struct ContextFigure {
    let text: String
    var width: Double = 0
    var strong = false
}

/// A part with its numbers in columns at the right edge. A long name goes on in the next line, the
/// numbers stay where they are.
struct ContextPartLine: View {
    let part: DataPart?
    let name: String
    let figures: [ContextFigure]
    /// For a line that opens: whether it is open. Nil draws no arrow.
    var isOpen: Bool? = nil

    /// The least width of a name beside its figures; with less they stand under it.
    private static let leastName = 88.0

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                title.frame(idealWidth: Self.leastName, maxWidth: .infinity, alignment: .leading)
                numbers(inColumns: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                title
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    Spacer(minLength: 0)
                    numbers(inColumns: false)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            ContextPartDot(part: part)
            nameText.fixedSize(horizontal: false, vertical: true)
            if let isOpen {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.av(symbol: Tokens.SymbolSize.small))
                    .foregroundStyle(Color.av.textTertiary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var nameText: some View {
        Text(verbatim: name)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
    }

    private func numbers(inColumns: Bool) -> some View {
        ForEach(Array(figures.enumerated()), id: \.offset) { _, figure in
            Text(verbatim: figure.text)
                .avStyle("body")
                .foregroundStyle(figure.strong ? Color.av.textPrimary : Color.av.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: inColumns ? figure.width : nil, alignment: .trailing)
        }
    }
}

/// Things in as many columns of one width as there is room for. Its height is the height of what
/// it holds: a lazy grid guesses that, and a card around it then ends too early.
struct ContextColumns: Layout {
    let least: Double

    private func columns(_ width: Double) -> (count: Int, width: Double) {
        let gap = Tokens.Spacing.s
        let count = max(1, Int((width + gap) / (least + gap)))
        return (count, (width - Double(count - 1) * gap) / Double(count))
    }

    private func rowHeights(_ width: Double, _ subviews: Subviews) -> [Double] {
        let columns = columns(width)
        return stride(from: 0, to: subviews.count, by: columns.count).map { start in
            subviews[start..<min(start + columns.count, subviews.count)].map {
                $0.sizeThatFits(ProposedViewSize(width: columns.width, height: nil)).height
            }.max() ?? 0
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let offered = proposal.width ?? least
        let width = offered.isFinite ? offered : least * Double(max(1, subviews.count))
        let rows = rowHeights(width, subviews)
        return CGSize(
            width: width,
            height: rows.reduce(0, +) + Double(max(0, rows.count - 1)) * Tokens.Spacing.xs)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let columns = columns(bounds.width)
        var y = bounds.minY
        for (row, height) in rowHeights(bounds.width, subviews).enumerated() {
            for column in 0..<columns.count {
                let index = row * columns.count + column
                guard index < subviews.count else { return }
                subviews[index].place(
                    at: CGPoint(
                        x: bounds.minX + Double(column) * (columns.width + Tokens.Spacing.s), y: y),
                    proposal: ProposedViewSize(width: columns.width, height: nil))
            }
            y += height + Tokens.Spacing.xs
        }
    }
}

/// A row that takes a click: the ground of a row under the pointer and the ring of the keyboard
/// focus, 2 pt wide and 2 pt away.
struct ContextRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: Configuration
        @Environment(\.isFocused) private var focused

        var body: some View {
            configuration.label
                .rowCardFrame()
                .cardFocusRing(focused, radius: Tokens.Radius.row)
                .focusEffectDisabled()
        }
    }
}
