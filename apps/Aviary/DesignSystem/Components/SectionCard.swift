import SwiftUI

/// A card with one subject (ruling G4): a section title in the `section` style, an optional
/// view at the right of the title (a link or a button), and the content below. The frame is
/// the refresh's card (`pageCard`: radius 16, the light top edge); the content keeps its
/// density.
public struct SectionCard<Accessory: View, Content: View>: View {
    let title: String
    let accessory: Accessory
    let content: Content

    /// Call it as `SectionCard("Title") { content } accessory: { link }`.
    public init(
        _ title: String, @ViewBuilder content: () -> Content,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(title)
                    .avTextStyle("section")
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Tokens.Spacing.s)
                accessory
            }
            content
        }
        .pageCard()
    }
}

extension SectionCard where Accessory == EmptyView {
    public init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(title, content: content, accessory: { EmptyView() })
    }
}

/// The one sentence a card or page shows when it has nothing to list (ruling G4).
public struct EmptyNote: View {
    let text: String

    public init(_ text: String) { self.text = text }

    public var body: some View {
        Text(text)
            .avTextStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A link-like button in the accent chart colour, for the right end of a card's title or the
/// end of a sentence.
public struct CardLink: View {
    let title: String
    let action: () -> Void

    public init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Text(title)
                .avTextStyle("bodyStrong")
                .foregroundStyle(Color.av.accentChart)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
    }
}

#Preview("SectionCard · Dark") {
    PreviewPanel(scheme: .dark) {
        SectionCard("Recent runs") {
            EmptyNote("No run has started yet.")
        } accessory: {
            CardLink("Show all") {}
        }
    }
}

#Preview("SectionCard · Light") {
    PreviewPanel(scheme: .light) {
        SectionCard("Base image") { EmptyNote("Not built yet.") }
    }
}
