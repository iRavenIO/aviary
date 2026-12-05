import SwiftUI

/// The sizes a notice reads (Preen's `Banner`).
enum NoticeMetrics {
    static let radius = Tokens.Radius.row
    // Spec is silent: Preen's banner fills with 12% of its colour and edges with 40%.
    static let fillOpacity = 0.12
    static let edgeOpacity = 0.4
    static let edgeWidth = 1.0
    static let horizontalPadding = Tokens.Spacing.m
    static let verticalPadding = Tokens.Spacing.s + ComponentMetrics.tightPadding
}

/// A warning that stays on its page: a symbol, a title and a sentence, on a banner with a
/// faint fill and an edge in the warning's colour. It has no close control.
public struct NoticeCard: View {
    let title: String
    let message: String
    let symbol: String
    let tone: Color

    public init(title: String, message: String, symbol: String, tone: Color) {
        self.title = title
        self.message = message
        self.symbol = symbol
        self.tone = tone
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: NoticeMetrics.radius, style: .continuous)
        HStack(alignment: .top, spacing: Tokens.Spacing.m) {
            Image(systemName: symbol)
                .foregroundStyle(tone)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(title)
                    .avTextStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                Text(message)
                    .avTextStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .readableLine()
            }
        }
        .padding(.horizontal, NoticeMetrics.horizontalPadding)
        .padding(.vertical, NoticeMetrics.verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                shape.fill(Color.av.bgCard)
                shape.fill(tone.opacity(NoticeMetrics.fillOpacity))
            }
        }
        .overlay(
            shape.strokeBorder(
                tone.opacity(NoticeMetrics.edgeOpacity), lineWidth: NoticeMetrics.edgeWidth)
        )
        .accessibilityElement(children: .combine)
    }
}

#Preview("NoticeCard · Dark") {
    PreviewPanel(scheme: .dark) {
        NoticeCard(
            title: "Preview build", message: "Use it only with projects you trust.",
            symbol: "exclamationmark.triangle", tone: Color.av.relaxed)
    }
}

#Preview("NoticeCard · Light") {
    PreviewPanel(scheme: .light) {
        NoticeCard(
            title: "Preview build", message: "Use it only with projects you trust.",
            symbol: "exclamationmark.triangle", tone: Color.av.relaxed)
    }
}
