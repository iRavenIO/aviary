import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

// What the tabs Timeline, Network, Containers and Memory of a run share.

/// The sizes of the four tabs.
enum RunTabMetrics {
    /// A tab lower than this starts with its picture (lanes, map) folded, so the list has room.
    static let lanesFrom = 520.0
    /// The map card, the chips, the search and the head of the table with five rows under it.
    static let mapFrom = 540.0
    /// The room the closed block list takes over the map.
    static let blockListRoom = 88.0
    /// The narrowest tab with the containers and the log side by side.
    static let twoColumnsFrom = 640.0
}

/// Parts in a line that goes on in the next one when the width ends, so none is cut.
struct TabFlow: Layout {
    var spacing: CGFloat = Tokens.Spacing.s
    var lineSpacing: CGFloat = Tokens.Spacing.s

    private struct Line {
        var parts: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func lines(_ width: CGFloat, _ subviews: Subviews) -> [Line] {
        var out: [Line] = []
        var line = Line()
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            if size.width > width {
                size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            }
            if !line.parts.isEmpty, line.width + spacing + size.width > width {
                out.append(line)
                line = Line()
            }
            line.width += (line.parts.isEmpty ? 0 : spacing) + size.width
            line.height = max(line.height, size.height)
            line.parts.append((index, size))
        }
        if !line.parts.isEmpty { out.append(line) }
        return out
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(proposal.width ?? .infinity, subviews)
        return CGSize(
            width: lines.map(\.width).max() ?? 0,
            height: lines.map(\.height).reduce(0, +)
                + CGFloat(max(0, lines.count - 1)) * lineSpacing)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        var y = bounds.minY
        for line in lines(proposal.width ?? bounds.width, subviews) {
            var x = bounds.minX
            for part in line.parts {
                subviews[part.index].place(
                    at: CGPoint(x: x, y: y + line.height / 2), anchor: .leading,
                    proposal: ProposedViewSize(part.size))
                x += part.size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }
}

/// A whole row as a button: a quiet ground under the pointer, the edge in `mark` when chosen and
/// the focus ring inside, because rows touch each other.
struct TabRowButtonStyle: ButtonStyle {
    var hovered = false
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        Look(configuration: configuration, drawnHovered: hovered, selected: selected)
    }

    private struct Look: View {
        let configuration: Configuration
        let drawnHovered: Bool
        let selected: Bool
        @Environment(\.isFocused) private var focused
        @State private var hovered = false

        private var ground: Color {
            if selected || configuration.isPressed { return Color.av.chosen }
            return hovered || drawnHovered ? Color.av.rowHover : Color.clear
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
            configuration.label
                .background(ground)
                .clipShape(shape)
                .cardFocusRing(focused, radius: Tokens.Radius.row, inside: true)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                .focusEffectDisabled()
        }
    }
}

/// A quiet line of a tab. It goes on in the next line, so it is never cut.
struct TabNote: View {
    let text: String
    /// The icon of something to know; the words keep the colour of text.
    var symbol: String?

    init(_ text: String, symbol: String? = nil) {
        self.text = text
        self.symbol = symbol
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.av(symbol: Tokens.SymbolSize.regular))
                    .foregroundStyle(Color.av.relaxed)
                    .accessibilityHidden(true)
            }
            Text(verbatim: text)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The record of a run cannot be read: before anything was read this is the whole tab, after that
/// one line over what was read before.
enum RecordFailure {
    static let title = "The record of this run could not be read"
    /// What the person can do; that nothing was lost is part of it.
    static let kept = "The record itself is not changed."
    static let older = "New events cannot be read now. This is what was read before."

    @MainActor static func page(_ error: String, retry: @escaping () async -> Void) -> some View {
        ProblemStateView(
            .failed, title: title, message: error, kept: kept, actionTitle: "Try again",
            action: { Task { await retry() } }
        )
        .fillsPage()
    }
}
