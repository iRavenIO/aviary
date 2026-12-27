import SwiftUI

/// The word of a timeline event type in capitals as the log writes it, with one width so rows align
///. A kind has its quiet ground and its word in one colour. A state (BLOCKED, ALERT,
/// GAP) has its icon in the state's colour and its word in the text's. CHECKPOINT and run
/// lifecycle events use the APPLY colours with their own word: pass `word` with the APPLY type.
public struct TypeBadge: View {
    let type: TimelineType
    let word: String

    public init(_ type: TimelineType, word: String? = nil) {
        self.type = type
        self.word = word ?? ComponentText.badgeText(type)
    }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if case .state = type.tone {
                Image(systemName: type.symbol)
                    .font(.av(symbol: Tokens.SymbolSize.regular))
                    .foregroundStyle(Color.av.mark(of: type))
            }
            Text(word)
                .avTextStyle("badge")
                .foregroundStyle(ink)
                .lineLimit(1)
        }
        .badgeFrame(ground, width: ComponentMetrics.typeBadgeWidth)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ComponentText.badgeSpoken(word))
    }

    private var ink: Color {
        if case .kind(let kind) = type.tone { return Color.av.kindWord(kind) }
        return Color.av.textPrimary
    }

    private var ground: Color {
        switch type.tone {
        case .kind(let kind): Color.av.kindGround(kind)
        case .state(let token): Color.av.named(token).opacity(ComponentMetrics.stateGround)
        }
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
