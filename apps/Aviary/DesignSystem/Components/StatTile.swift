import SwiftUI

/// One number of a page's first row: a label, the number in the large `metric` style
/// and up to two lines under it. A quiet line icon shows what the number is about. A tile with an
/// action is a button.
public struct StatTileItem: Identifiable, Sendable {
    public var id: String { label }
    public let label: String
    public let value: String
    /// The line under the number.
    public let detail: String?
    /// A second line, such as "3 ended" under "In 1 run".
    public let note: String?
    /// The colour of a dot beside the label of a tile that has no symbol. It only repeats the
    /// label.
    public let tone: Color?
    public let symbol: String?
    /// What a click opens; nil for a tile that only tells.
    public let action: (@MainActor @Sendable () -> Void)?

    public init(
        _ label: String, value: String, detail: String? = nil, note: String? = nil,
        tone: Color? = nil, symbol: String? = nil,
        action: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.label = label
        self.value = value
        self.detail = detail
        self.note = note
        self.tone = tone
        self.symbol = symbol
        self.action = action
    }

    /// What VoiceOver reads: "Running, 2" and the lines under it.
    public var spoken: String {
        ([label + ", " + value] + [detail, note].compactMap { $0 }).joined(separator: ". ")
    }
}

/// The sizes a tile reads.
enum StatTileMetrics {
    static let radius = Tokens.Radius.card
    // How far a number may shrink before it is cut, at the narrowest tile.
    static let leastValueScale = 0.7
    /// Higher than the icon, so the numbers of a row of tiles stand in one line.
    static let labelHeight = Tokens.Spacing.l + Tokens.Spacing.xs
    /// The line between two numbers.
    static let lineWidth = PageLayout.cardBorder

    /// How many tiles stand in each line. Every line fills the width, so the band ends flush: five
    /// tiles in a width for four stand as three and two.
    static func lines(count: Int, width: Double) -> [Int] {
        guard count > 0 else { return [] }
        let fit = AdaptiveGrid.columns(
            count: count, width: width, minWidth: PageLayout.tileMinWidth, spacing: lineWidth)
        let lines = (count + fit - 1) / fit
        return (0..<lines).map { count / lines + ($0 < count % lines ? 1 : 0) }
    }
}

/// One number of the band.
private struct StatTile: View {
    let item: StatTileItem

    init(_ item: StatTileItem) { self.item = item }

    var body: some View {
        if let action = item.action {
            Button(action: action) { content }
                .buttonStyle(StatTileButtonStyle())
                .accessibilityLabel(item.spoken)
        } else {
            content
                .statTileCell(hovered: false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.spoken)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                if let symbol = item.symbol {
                    LineIcon(symbol).foregroundStyle(Color.av.textTertiary)
                } else if let tone = item.tone {
                    Circle().fill(tone)
                        .frame(
                            width: ComponentMetrics.pillDotSize,
                            height: ComponentMetrics.pillDotSize)
                }
                Text(item.label)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(2)
            }
            .frame(minHeight: StatTileMetrics.labelHeight)
            HStack(spacing: Tokens.Spacing.xs) {
                Text(item.value)
                    .metricText()
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(StatTileMetrics.leastValueScale)
                if item.action != nil {
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(Font.av(symbol: Tokens.SymbolSize.small))
                        .foregroundStyle(Color.av.textTertiary)
                }
            }
            ForEach([item.detail, item.note].compactMap { $0 }, id: \.self) { line in
                Text(line)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(2)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

extension View {
    /// The place of one number in the band, and its light under the pointer.
    func statTileCell(hovered: Bool) -> some View {
        padding(.horizontal, Tokens.Spacing.l)
            .padding(.vertical, Tokens.Spacing.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                ZStack {
                    Color.av.bgCard
                    if hovered { Color.av.quietHover }
                }
            }
            .contentShape(Rectangle())
    }
}

private struct StatTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: Configuration
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            configuration.label
                .statTileCell(hovered: hovered || configuration.isPressed)
                .cardFocusRing(focused, radius: StatTileMetrics.radius, inside: true)
                .onHover { hovered = $0 }
                .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
                .focusEffectDisabled()
        }
    }
}

/// The numbers of a page on one quiet card, a hairline between each two: one line in a wide page,
/// more in a narrow one.
public struct StatTileRow: View {
    let items: [StatTileItem]

    public init(_ items: [StatTileItem]) { self.items = items }

    public var body: some View {
        StatTileBand { ForEach(items) { StatTile($0) } }
    }
}

/// The card of the band. The hairlines are its ground, seen between the cells.
struct StatTileBand<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StatTileMetrics.radius, style: .continuous)
        StatTileLayout { content }
            .background(Color.av.separator)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(Color.av.separator, lineWidth: StatTileMetrics.lineWidth)
                    .allowsHitTesting(false))
    }
}

/// Lines of equal cells that fill the width, each line as high as its highest cell.
private struct StatTileLayout: Layout {
    private func frames(_ width: Double, _ subviews: Subviews) -> [CGRect] {
        let gap = StatTileMetrics.lineWidth
        var frames: [CGRect] = []
        var y = 0.0
        for count in StatTileMetrics.lines(count: subviews.count, width: width) {
            // On whole points, so every hairline is sharp.
            let edges = (0...count).map { (Double($0) * (width + gap) / Double(count)).rounded() }
            let cells = subviews[frames.count..<(frames.count + count)]
            let widths = (0..<count).map { max(0, edges[$0 + 1] - edges[$0] - gap) }
            let height =
                zip(cells, widths).map {
                    $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height
                }.max() ?? 0
            for (index, cell) in widths.enumerated() {
                frames.append(CGRect(x: edges[index], y: y, width: cell, height: height))
            }
            y += height + gap
        }
        return frames
    }

    private func width(_ proposal: ProposedViewSize, _ subviews: Subviews) -> Double {
        guard let width = proposal.width, width.isFinite else {
            return Double(subviews.count) * (PageLayout.tileMinWidth + StatTileMetrics.lineWidth)
        }
        return width
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = width(proposal, subviews)
        return CGSize(width: width, height: frames(width, subviews).last?.maxY ?? 0)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        for (cell, frame) in zip(subviews, frames(bounds.width, subviews)) {
            cell.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size))
        }
    }
}

#Preview("StatTileRow · Dark") {
    PreviewPanel(scheme: .dark) { StatTileGallery() }
}

#Preview("StatTileRow · Light") {
    PreviewPanel(scheme: .light) { StatTileGallery() }
}

private struct StatTileGallery: View {
    var body: some View {
        StatTileRow([
            StatTileItem("Running", value: "2", symbol: "play") {},
            StatTileItem("On standby", value: "1", symbol: "pause"),
            StatTileItem(
                "Changes to review", value: "12", detail: "In 1 run", note: "3 ended",
                symbol: "checkmark.circle"),
            StatTileItem("Free disk", value: "2.5 GB", symbol: "internaldrive"),
        ])
    }
}
