import SwiftUI

/// Sizes shared by the pages of the main window that Tokens.swift does not
/// hold.
public enum PageLayout {
    // A page fills the width it gets; only a long line of body text keeps a limit.
    public static let readableWidth = Tokens.Reading.width
    // The narrowest a column of cards may be before the page shows one column.
    public static let columnMinWidth = 300.0
    // The narrowest a stat tile may be, so the longest label ("Changes to
    // review") fits on one line.
    public static let tileMinWidth = 150.0
    // The edge of a card, as the hairlines of 4.2.
    public static let cardBorder = 1.0
    // The edge of a card that carries a warning.
    public static let noticeBorder = 1.5
}

/// The sizes a page card reads: radius 16, a padding of 16 and a line of 1 pt.
enum CardMetrics {
    static let radius = Tokens.Radius.card
    static let padding = Tokens.Spacing.l
    static let edgeWidth = PageLayout.cardBorder
    static let noticeWidth = PageLayout.noticeBorder
}

extension View {
    /// The look of every card of a page: padded, flat on `bgCard`, with a line in `separator` or
    /// in the colour of a warning.
    public func pageCard(border: Color? = nil) -> some View {
        modifier(PageCard(border: border))
    }

    /// A page's content: padded like the content area (4.5), as wide as the page,
    /// placed at the top left.
    public func pageColumn() -> some View {
        self
            .padding(Tokens.Spacing.contentPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// A long line of body text: no wider than `PageLayout.readableWidth`, at the left.
    public func readableLine() -> some View {
        frame(maxWidth: PageLayout.readableWidth, alignment: .leading)
    }
}

private struct PageCard: ViewModifier {
    let border: Color?
    private var reading = ControlReading()

    init(border: Color?) { self.border = border }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: CardMetrics.radius, style: .continuous)
        content
            .padding(CardMetrics.padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgCard, in: shape)
            .overlay(
                shape.strokeBorder(
                    border ?? Color.av.named(reading.lineToken),
                    lineWidth: border == nil ? CardMetrics.edgeWidth : CardMetrics.noticeWidth)
            )
    }
}

/// Cards or tiles in as many equal columns as the width holds, each at least `minWidth` wide. The items are spread evenly over the rows: six items in a width for four go
/// three to a row, not four and two. Each row is as tall as its tallest item, and every item
/// is offered the full height of its row.
public struct AdaptiveGrid: Layout {
    let minWidth: CGFloat
    let spacing: CGFloat

    public init(minWidth: CGFloat, spacing: CGFloat = Tokens.Spacing.cardGap) {
        self.minWidth = minWidth
        self.spacing = spacing
    }

    /// How many columns `count` items take in `width`.
    public static func columns(count: Int, width: CGFloat, minWidth: CGFloat, spacing: CGFloat)
        -> Int
    {
        guard count > 0 else { return 1 }
        guard width.isFinite else { return count }
        let fit = max(1, Int((width + spacing) / (minWidth + spacing)))
        let most = min(count, fit)
        let rows = (count + most - 1) / most
        return (count + rows - 1) / rows
    }

    private struct Plan {
        let columns: Int
        let columnWidth: CGFloat
        let rowHeights: [CGFloat]
    }

    private func plan(width: CGFloat?, subviews: Subviews) -> Plan {
        let count = subviews.count
        let available = width ?? (CGFloat(count) * (minWidth + spacing) - spacing)
        let columns = Self.columns(
            count: count, width: available, minWidth: minWidth, spacing: spacing)
        let columnWidth = max(0, (available - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        var heights: [CGFloat] = []
        for start in stride(from: 0, to: count, by: columns) {
            let row = subviews[start..<min(start + columns, count)]
            let tallest =
                row.map {
                    $0.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height
                }.max() ?? 0
            heights.append(tallest)
        }
        return Plan(columns: columns, columnWidth: columnWidth, rowHeights: heights)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ())
        -> CGSize
    {
        guard !subviews.isEmpty else { return .zero }
        let plan = plan(width: proposal.width, subviews: subviews)
        let height =
            plan.rowHeights.reduce(0, +) + CGFloat(max(0, plan.rowHeights.count - 1)) * spacing
        let width =
            proposal.width
            ?? (CGFloat(plan.columns) * plan.columnWidth + CGFloat(plan.columns - 1) * spacing)
        return CGSize(width: width, height: height)
    }

    public func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        let plan = plan(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (rowIndex, height) in plan.rowHeights.enumerated() {
            for column in 0..<plan.columns {
                let index = rowIndex * plan.columns + column
                guard index < subviews.count else { break }
                let x = bounds.minX + CGFloat(column) * (plan.columnWidth + spacing)
                subviews[index].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: plan.columnWidth, height: height))
            }
            y += height + spacing
        }
    }
}
