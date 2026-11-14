import SwiftUI

/// Badge text on bgRaised: DEFAULT, GLOBAL, AGENT, PROJECT, RUN (4.6).
public struct OriginBadge: View {
    let origin: ConfigOrigin

    public init(_ origin: ConfigOrigin) { self.origin = origin }

    public var body: some View {
        Text(ComponentText.originText(origin))
            .avTextStyle("badge")
            .foregroundStyle(Color.av.textSecondary)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .background(
                Color.av.bgRaised, in: RoundedRectangle(cornerRadius: Tokens.Radius.badge)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ComponentText.originSpoken(origin))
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
