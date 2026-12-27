import AviaryDesignSystem
import SwiftUI

/// Rows of a card that take a click: the words begin at the card's inner edge, a hairline stands
/// between two rows, and the light of the pointer and the ring of the keyboard reach a little past
/// the words. Used as the style of the row's button.
struct ListRowStyle: ButtonStyle {
    /// How far the light reaches past the words, at the left and the right.
    static let reach = Tokens.Spacing.s

    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: Configuration
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            configuration.label
                .listRow()
                .background {
                    RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
                        .fill(hovered || configuration.isPressed ? Color.av.rowHover : Color.clear)
                        .cardFocusRing(focused, radius: Tokens.Radius.row, inside: true)
                        .padding(.horizontal, -ListRowStyle.reach)
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
                .focusEffectDisabled()
        }
    }
}

extension View {
    /// The room of one row in a card, with or without a click.
    func listRow() -> some View {
        padding(.vertical, Tokens.Spacing.s)
            .frame(maxWidth: .infinity, minHeight: Tokens.RowHeight.row, alignment: .leading)
    }
}

/// The hairline between two rows of a card.
struct ListRowLine: View {
    var body: some View { Color.av.separator.frame(height: PageLayout.cardBorder) }
}

/// A sentence that the person should notice, as a sign in the state's colour and the words in the
/// text's; a note without a state has no sign.
struct NoteLine: View {
    enum Kind { case plain, warning, failure }

    let text: String
    var kind = Kind.plain

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            switch kind {
            case .plain: EmptyView()
            case .warning: sign("exclamationmark.triangle", Color.av.relaxed)
            case .failure: sign(Tokens.Icons.State.failed.symbol, Color.av.degraded)
            }
            Text(verbatim: text)
                .avStyle(kind == .plain ? "caption" : "body")
                .foregroundStyle(kind == .plain ? Color.av.textSecondary : Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func sign(_ symbol: String, _ tone: Color) -> some View {
        Image(systemName: symbol)
            .font(.av(symbol: Tokens.SymbolSize.regular))
            .foregroundStyle(tone)
            .accessibilityHidden(true)
    }
}
