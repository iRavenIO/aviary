import SwiftUI

/// Uppercase capsule for a timeline event type, fixed 84 pt wide so rows align (4.3, 4.6).
/// CHECKPOINT and run lifecycle events use the APPLY colours with their own word: pass
/// `word` with the APPLY type.
public struct TypeBadge: View {
    let type: TimelineType
    let word: String

    public init(_ type: TimelineType, word: String? = nil) {
        self.type = type
        self.word = word ?? ComponentText.badgeText(type)
    }

    public var body: some View {
        Text(word)
            .avTextStyle("badge")
            .foregroundStyle(Color.av.badgeText(type))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.vertical, Tokens.Spacing.xs)
            .frame(width: ComponentMetrics.typeBadgeWidth)
            .background(Color.av.badgeBackground(type), in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ComponentText.badgeSpoken(word))
    }
}

#Preview("TypeBadge · Dark") {
    PreviewPanel(scheme: .dark) { TypeBadgeGallery() }
}

#Preview("TypeBadge · Light") {
    PreviewPanel(scheme: .light) { TypeBadgeGallery() }
}

private struct TypeBadgeGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(Tokens.timelineTypes, id: \.word) { TypeBadge($0) }
            if let apply = Tokens.timelineTypes.first(where: { $0.word == "APPLY" }) {
                TypeBadge(apply, word: "CHECKPOINT")
            }
        }
    }
}
