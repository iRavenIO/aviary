import SwiftUI

/// Where a value comes from, on `quiet`: Default, Global, Agent, Project, Run.
public struct OriginBadge: View {
    let word: String
    let spoken: String

    public init(_ origin: ConfigOrigin) {
        self.init(
            word: ComponentText.originText(origin), spoken: ComponentText.originSpoken(origin))
    }

    /// A level that this type does not name, such as the policy of the Mac.
    public init(word: String, spoken: String) {
        self.word = word
        self.spoken = spoken
    }

    public var body: some View {
        Text(verbatim: word)
            .avTextStyle("badge")
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
            .badgeFrame(Color.av.quiet)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
    }
}

#Preview("OriginBadge · Dark") {
    PreviewPanel(scheme: .dark) { OriginBadgeGallery() }
}

#Preview("OriginBadge · Light") {
    PreviewPanel(scheme: .light) { OriginBadgeGallery() }
}

private struct OriginBadgeGallery: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(ConfigOrigin.allCases, id: \.self) { OriginBadge($0) }
        }
    }
}
