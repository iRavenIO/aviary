import SwiftUI

// What cards, rows, tiles and state marks share: the focus ring, the ground of a chosen row, the
// two heights of a row, a line of parts that wraps, and the pill of a state.

/// The sizes these parts read.
enum CardPartMetrics {
    static let focusRingWidth = FocusRingMetrics.width
    // 2 pt away from the thing, and the ring itself is 2 pt.
    static let focusRingOutset = 4.0
    /// A row with one line, and a row with two.
    static let rowHeight = Tokens.RowHeight.row
    static let tallRowHeight = Tokens.RowHeight.rowTwo

    /// The height of a row whose content needs `natural`: 40, 52, or what it needs above that.
    static func rowHeight(for natural: Double) -> Double {
        if natural <= rowHeight { return rowHeight }
        return max(natural, tallRowHeight)
    }
}

extension View {
    /// The ring of the keyboard focus around a thing with corners of `radius`. With `inside` it
    /// stands within the thing, for one that touches its neighbours or is cut at its edge.
    public func cardFocusRing(_ focused: Bool, radius: Double, inside: Bool = false) -> some View {
        let out = inside ? 0 : CardPartMetrics.focusRingOutset
        return overlay {
            RoundedRectangle(cornerRadius: radius + out, style: .continuous)
                .strokeBorder(Color.av.focusRing, lineWidth: CardPartMetrics.focusRingWidth)
                .padding(-out)
                .opacity(focused ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// The font of a large number that stands alone. Its figures have their own widths: with
    /// figures of one width "2.5 GB" falls apart at the point.
    func metricText() -> some View {
        let token = Tokens.textStyle("metric")
        return font(
            Font.av(
                TextStyleToken(
                    name: token.name, monospaced: token.monospaced, size: token.size,
                    weight: token.weight, tabularDigits: false, usedFor: token.usedFor,
                    display: token.display, colorToken: token.colorToken)))
    }
}

/// The ground of a row: `chosen` when it is chosen, `quietHover` under the pointer when it takes a
/// click, otherwise none.
struct RowGround: View {
    let selected: Bool
    let hovered: Bool
    let interactive: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: RowCardMetrics.radius, style: .continuous)
        let token = RowCardMetrics.fillToken(
            selected: selected, hovered: hovered, interactive: interactive)
        shape.fill(token.map { Color.av.named($0) } ?? Color.clear)
    }
}

/// Gives one row the height 40 or 52. A row that needs more gets what it needs, so nothing in it
/// is cut.
struct RowHeightLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let row = subviews.first else { return .zero }
        let size = row.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: CardPartMetrics.rowHeight(for: size.height))
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        subviews.first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// Parts in a line that goes on in the next one when the width ends.
struct WrapLayout: Layout {
    var spacing: CGFloat = Tokens.Spacing.s

    private func lines(_ width: CGFloat, _ subviews: Subviews) -> [[(index: Int, size: CGSize)]] {
        var lines: [[(index: Int, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append((index, size))
            x += size.width + spacing
        }
        return lines
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(proposal.width ?? .infinity, subviews)
        let widths = lines.map { line in
            line.reduce(0) { $0 + $1.size.width } + CGFloat(max(0, line.count - 1)) * spacing
        }
        let heights = lines.map { line in line.map(\.size.height).max() ?? 0 }
        return CGSize(
            width: widths.max() ?? 0,
            height: heights.reduce(0, +) + CGFloat(max(0, lines.count - 1)) * spacing)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        var y = bounds.minY
        for line in lines(bounds.width, subviews) {
            let height = line.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for part in line {
                subviews[part.index].place(
                    at: CGPoint(x: x, y: y + height / 2), anchor: .leading,
                    proposal: ProposedViewSize(part.size))
                x += part.size.width + spacing
            }
            y += height + spacing
        }
    }
}

extension View {
    /// The one shape of a badge: 22 pt high, fully round, 8 pt of room at each side. `width` gives
    /// badges of a column one width.
    func badgeFrame(_ ground: Color, width: CGFloat? = nil) -> some View {
        padding(.horizontal, width == nil ? Tokens.Spacing.s : 0)
            .frame(width: width, height: Tokens.Control.badge)
            .background(ground, in: Capsule())
    }
}

/// The sign beside the word of a state: a symbol, or a dot for a word that has none.
enum StateSign: Sendable, Equatable {
    case dot
    case symbol(String)
    /// Work whose share is known, from 0 to 1.
    case progress(Double)
}

/// The pill of every state: a sign in the state's colour and the word in the text's colour, on 10 percent of the state's colour.
struct StatePill: View {
    let word: String
    let sign: StateSign
    let tone: Color

    // The ring of a build and its stroke.
    static let signSize = Tokens.SymbolSize.regular
    private let ringStroke = 2.0

    var body: some View {
        HStack(spacing: Tokens.Spacing.xs + ComponentMetrics.tightPadding) {
            signView
            Text(verbatim: word)
                .avTextStyle("badge")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
        }
        .badgeFrame(tone.opacity(ComponentMetrics.stateGround))
    }

    @ViewBuilder private var signView: some View {
        switch sign {
        case .dot:
            Circle().fill(tone)
                .frame(width: ComponentMetrics.pillDotSize, height: ComponentMetrics.pillDotSize)
        case .symbol(let name):
            Image(systemName: name)
                .font(Font.av(symbol: Self.signSize))
                .foregroundStyle(tone)
        case .progress(let share):
            ZStack {
                Circle().stroke(Color.av.quietHover, lineWidth: ringStroke)
                Circle().trim(from: 0, to: min(max(share, 0), 1))
                    .stroke(tone, style: StrokeStyle(lineWidth: ringStroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: Self.signSize, height: Self.signSize)
        }
    }
}
