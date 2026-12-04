import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The split of the context window by kind (ruling H5), drawn under the meter: a segmented bar,
/// one row per part with its estimated tokens and percent of the window, then the free space.
struct ContextSplitView: View {
    let rows: [ContextShare]
    let free: ContextShare?

    static let caption = "Estimated from the size of each part"

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            bar
            VStack(spacing: Tokens.Spacing.xs) {
                ForEach(rows) { row in line(row) }
                if let free { line(free) }
            }
            Text(Self.caption)
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Context by kind")
    }

    private var bar: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ForEach(rows) { row in
                    Rectangle()
                        .fill(Self.color(row.kind))
                        .frame(width: proxy.size.width * row.fraction)
                }
                Spacer(minLength: 0)
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .background(Color.av.bgRaised)
            .clipShape(Capsule())
        }
        .frame(height: Tokens.Spacing.s)
        .accessibilityHidden(true)
    }

    private func line(_ row: ContextShare) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Circle()
                .fill(Self.color(row.kind))
                .frame(width: Tokens.Spacing.s, height: Tokens.Spacing.s)
                .accessibilityHidden(true)
            Text(row.label)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textSecondary)
                .layoutPriority(1)
            Spacer(minLength: Tokens.Spacing.s)
            Text(verbatim: SessionText.compact(row.tokens))
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize()
            Text(verbatim: SessionText.percent(row.fraction))
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .frame(minWidth: Tokens.Spacing.xl + Tokens.Spacing.s, alignment: .trailing)
                .fixedSize()
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    /// The colour of a kind, from the design system: the timeline's colours where a kind matches
    /// a timeline type, else the badge text colour of another type.
    static func color(_ kind: ContextPart.Kind) -> Color {
        func type(_ word: String) -> Color {
            guard let t = Tokens.timelineType(word: word) else { return Color.av.textTertiary }
            return Color.av.lane(t) ?? Color.av.badgeText(t)
        }
        func badge(_ word: String) -> Color {
            guard let t = Tokens.timelineType(word: word) else { return Color.av.textTertiary }
            return Color.av.badgeText(t)
        }
        switch kind {
        case .systemPrompt: return type("SYSTEM")
        case .tools: return badge("PROCESS")
        case .mcpTools: return badge("NET")
        case .reminders: return type("CONTEXT")
        case .userText: return type("USER")
        case .agentText: return type("ASSISTANT")
        case .toolCalls: return type("TOOL")
        case .toolResults: return badge("FILE")
        case .other: return badge("APPLY")
        case .answer: return Color.av.accentChart
        case .free: return Color.av.bgRaised
        }
    }
}
