import SwiftUI

// Shared helpers for the components: the text style modifier, spec 4.6 sizes that Tokens.swift
// does not hold, and the dark and light preview host.

enum ComponentMetrics {
    // Spec 4.6: fixed width of the type badge so rows align.
    static let typeBadgeWidth = 84.0
    // Spec 4.6: icon button is a 32 pt square with a 1 pt border and a 14 pt symbol.
    static let iconButtonSize = 32.0
    static let iconButtonBorder = 1.0
    static let iconButtonSymbolSize = 14.0
    // Spec spells out 14% for badge tints in the light appearance (4.3); the same tint is
    // used for pills in both. Spec is silent on pill tint strength.
    static let tintOpacity = 0.14
    // Spec is silent: sizes of the status dot and the filter chip symbol.
    static let pillDotSize = 6.0
    static let chipSymbolSize = 10.0
    static let tabSymbolSize = 12.0
    // Token missing: Tokens.Spacing has no 2 pt step; used for tight vertical padding.
    static let tightPadding = 2.0
}

extension View {
    /// Applies a typography style of 4.4 by name: font, upper case and tracking.
    func avTextStyle(_ name: String) -> some View {
        let style = Tokens.textStyle(name)
        return
            self
            .font(Font.av(style))
            .textCase(style.uppercase ? .uppercase : nil)
            .tracking(style.tracking)
    }
}

/// A panel with the window background in a fixed colour scheme, used by previews.
struct PreviewPanel<Content: View>: View {
    let scheme: ColorScheme
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(Tokens.Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
    }
}
