import SwiftUI

/// Sizes shared by the pages of the main window (rulings G4 and H4) that Tokens.swift does not
/// hold.
public enum PageLayout {
    // Ruling H4: a page fills the width it gets; only a long line of body text keeps a limit.
    // Spec is silent: the longest line of body text, about 100 characters at 13 pt.
    public static let readableWidth = 720.0
    // Spec is silent: the narrowest a column of cards may be before the page shows one column.
    public static let columnMinWidth = 300.0
    // Spec is silent: the narrowest a stat tile may be, so the longest label ("Changes to
    // review") fits on one line.
    public static let tileMinWidth = 150.0
    // Spec is silent: the edge of a card, as the hairlines of 4.2.
    public static let cardBorder = 1.0
    // Spec is silent: the edge of a card that carries a warning.
    public static let noticeBorder = 1.5
    /// Design refresh plan, section 3.3: the glow behind the page top fades out within this
    /// distance of the top left corner, so the cards and tables below keep a calm ground.
    public static let glowRadius = 320.0
}

/// The sizes a page card reads (design refresh plan, section 3.1): radius 16, a padding of
/// 16 and a 1 pt edge. The density of the content inside stays.
enum CardMetrics {
    static let radius = Tokens.Radius.card
    static let padding = Tokens.Spacing.l
    static let edgeWidth = PageLayout.cardBorder
    static let noticeWidth = PageLayout.noticeBorder
}

/// The soft violet glow behind the top of a page (design refresh plan, section 3.3). It
/// takes no click and no room.
public struct PageGlow: View {
    public init() {}

    public var body: some View {
        RadialGradient(
            colors: [Color.av.glow, .clear], center: .topLeading, startRadius: 0,
            endRadius: PageLayout.glowRadius
        )
        .frame(height: PageLayout.glowRadius)
        .frame(maxWidth: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// The look of every card of a page: padded, on `bgCard`, with the light top edge of the
    /// refresh (`edgeGradient`) or the colour of a warning.
    public func pageCard(border: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: CardMetrics.radius, style: .continuous)
        return
            self
            .padding(CardMetrics.padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgCard, in: shape)
            .cardElevation()
            .overlay {
                if let border {
                    shape.strokeBorder(border, lineWidth: CardMetrics.noticeWidth)
                } else {
                    shape.strokeBorder(Color.av.edgeGradient, lineWidth: CardMetrics.edgeWidth)
                }
            }
    }

    /// The one shadow of a raised surface (`Tokens.Elevation.card`).
    public func cardElevation() -> some View {
        shadow(
            color: Color.av.cardShadow, radius: Tokens.Elevation.card.radius,
            x: 0, y: Tokens.Elevation.card.y)
    }

    /// A page's content: padded like the content area (4.5), as wide as the page (ruling H4),
    /// placed at the top left. The glow is the window's (`WindowBackdrop`), not the page's.
    public func pageColumn() -> some View {
        self
            .padding(Tokens.Spacing.contentPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// Kept for the callers of the refresh: the glow now lies once behind the whole window
    /// (`WindowBackdrop`), so a page adds none of its own.
    public func pageGlow() -> some View { self }

    /// A long line of body text: no wider than `PageLayout.readableWidth`, at the left.
    public func readableLine() -> some View {
        frame(maxWidth: PageLayout.readableWidth, alignment: .leading)
    }
}

/// The one ground of the main window (owner's review of 6 December 2026): the base colour, the
/// violet glow from the top left corner and a faint glow from the bottom right. It is drawn
/// once, behind the sidebar and every page. Under Reduce Transparency it is the base colour.
public struct WindowBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init() {}

    public var body: some View {
        ZStack {
            Color.av.bgWindow
            if !reduceTransparency {
                RadialGradient(
                    colors: [Color.av.glow, .clear], center: .topLeading, startRadius: 0,
                    endRadius: Tokens.WindowGround.glowRadius)
                RadialGradient(
                    colors: [Color.av.glowFaint, .clear], center: .bottomTrailing,
                    startRadius: 0, endRadius: Tokens.WindowGround.faintGlowRadius)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Cards or tiles in as many equal columns as the width holds, each at least `minWidth` wide
/// (ruling H4). The items are spread evenly over the rows: six items in a width for four go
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
