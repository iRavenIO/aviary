import SwiftUI

/// Sizes shared by the pages of the main window (ruling G4) that Tokens.swift does not hold.
public enum PageLayout {
    // Spec is silent: how wide a page's content may grow. Lines stay readable in a wide window.
    public static let readableWidth = 880.0
    // Spec is silent: the narrowest a column of cards may be before the page shows one column.
    public static let columnMinWidth = 300.0
    // Spec is silent: the narrowest a stat tile may be before the tiles wrap to two per row.
    public static let tileMinWidth = 120.0
    // Spec is silent: the edge of a card, as the hairlines of 4.2.
    public static let cardBorder = 1.0
    // Spec is silent: the edge of a card that carries a warning.
    public static let noticeBorder = 1.5
}

extension View {
    /// The look of every card of a page: padded, on `bgCard`, with a hairline edge or the
    /// colour of a warning.
    public func pageCard(border: Color? = nil) -> some View {
        self
            .padding(Tokens.Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .strokeBorder(
                        border ?? Color.av.separator,
                        lineWidth: border == nil ? PageLayout.cardBorder : PageLayout.noticeBorder)
            )
    }

    /// A page's content: padded like the content area (4.5), no wider than `readableWidth`,
    /// and placed at the top left.
    public func pageColumn() -> some View {
        self
            .padding(Tokens.Spacing.contentPadding)
            .frame(maxWidth: PageLayout.readableWidth, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
