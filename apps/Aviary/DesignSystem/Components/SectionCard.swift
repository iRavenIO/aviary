import SwiftUI

/// The head of a card: its name in the `cardTitle` style and an optional view at the right end (a
/// link or a button). It is as high as a button with or without one, so the names of cards that
/// stand side by side are in one line.
public struct CardHead<Accessory: View>: View {
    let title: String
    let accessory: Accessory

    public init(_ title: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.accessory = accessory()
    }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(title)
                .avTextStyle("cardTitle")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Tokens.Spacing.s)
            accessory
        }
        .frame(minHeight: Tokens.Control.height)
    }
}

extension CardHead where Accessory == EmptyView {
    public init(_ title: String) { self.init(title, accessory: { EmptyView() }) }
}

/// A card with one subject: its head and the content below, 12 pt under the words of the
/// head: the head is higher than its words, so the space between them is smaller. The frame is
/// `pageCard`.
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
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            CardHead(title) { accessory }
                .padding(.bottom, Accessory.self == EmptyView.self ? 0 : Tokens.Spacing.xs)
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

/// The one sentence a card shows when it has nothing to list, and the button that
/// changes it when there is one.
public struct EmptyNote: View {
    let text: String
    let actionTitle: String?
    let action: (() -> Void)?

    public init(_ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.text = text
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            Text(text)
                .avTextStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .readableLine()
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.secondaryPill)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A word that takes a click, in the `link` colour, for the right end of a card's name or the
/// end of a sentence.
public struct CardLink: View {
    let title: String
    let action: () -> Void

    public init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    public var body: some View {
        Button(title, action: action).buttonStyle(CardLinkStyle())
    }
}

/// `link` in the strong text, underlined under the pointer.
private struct CardLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: Configuration
        @Environment(\.isFocused) private var focused
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            configuration.label
                .avTextStyle("bodyStrong")
                .foregroundStyle(enabled ? Color.av.link : Color.av.textTertiary)
                .underline(hovered && enabled)
                .lineLimit(1)
                .contentShape(Rectangle())
                .cardFocusRing(focused && enabled, radius: 0)
                .onHover { hovered = $0 }
                .focusEffectDisabled()
        }
    }
}

#Preview("SectionCard · Dark") {
    PreviewPanel(scheme: .dark) {
        SectionCard("Recent runs") {
            EmptyNote("No run has started yet.", actionTitle: "New Run") {}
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
