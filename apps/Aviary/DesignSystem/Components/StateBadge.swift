import SwiftUI

/// A dot and a word on a capsule tinted in the same colour, such as the state of the background
/// service. The colour only repeats the word (4.3).
public struct StateBadge: View {
    let word: String
    let tone: Color

    public init(_ word: String, tone: Color) {
        self.word = word
        self.tone = tone
    }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.xs + ComponentMetrics.tightPadding) {
            Circle().fill(tone)
                .frame(width: ComponentMetrics.pillDotSize, height: ComponentMetrics.pillDotSize)
            Text(word)
                .avTextStyle("badge")
                .foregroundStyle(tone)
                .lineLimit(1)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.xs)
        .background(tone.opacity(ComponentMetrics.tintOpacity), in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(word)
    }
}

#Preview("StateBadge · Dark") {
    PreviewPanel(scheme: .dark) {
        HStack {
            StateBadge("Running", tone: Color.av.stateRunning)
            StateBadge("Not reachable", tone: Color.av.degraded)
        }
    }
}

#Preview("StateBadge · Light") {
    PreviewPanel(scheme: .light) { StateBadge("Starting", tone: Color.av.relaxed) }
}
