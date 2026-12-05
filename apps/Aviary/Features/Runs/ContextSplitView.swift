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

    /// Preen's segmented bar, one part per kind with the kind's category tint.
    private var bar: some View {
        SegmentedMeterBar(
            segments: rows.map {
                MeterSegment(
                    id: $0.label, name: $0.label, value: $0.fraction, tint: Self.tint($0.kind),
                    figure: SessionText.percent($0.fraction))
            }, limit: 1)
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

    /// The colour of a kind: its category tint (a tint means a category, never a status), or
    /// the bar's ground for the free space.
    static func color(_ kind: ContextPart.Kind) -> Color {
        tint(kind).map { Color.av.tint($0) } ?? Color.av.bgRaised
    }

    /// The category tint of a kind; nil for the free space.
    static func tint(_ kind: ContextPart.Kind) -> CategoryTint? {
        switch kind {
        case .systemPrompt: .violet
        case .tools: .blue
        case .mcpTools: .cyan
        case .reminders: .amber
        case .userText: .pink
        case .agentText: .brown
        case .toolCalls: .orange
        case .toolResults: .teal
        case .other: .slate
        case .answer: .indigo
        case .free: nil
        }
    }
}
