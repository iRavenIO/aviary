import SwiftUI

/// A warning that stays on its page: a symbol, a title and a sentence, on a card whose edge
/// takes the warning's colour. It has no close control.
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
        .pageCard(border: tone)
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
