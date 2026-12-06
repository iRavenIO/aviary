import SwiftUI

/// The sizes the effort bar reads.
enum EffortBarMetrics {
    // Spec is silent: a step is a small capsule of 12 by 6 pt, 3 pt apart, so five steps and
    // the word fit in the session panel's Effort picker.
    static let stepWidth = 12.0
    static let stepHeight = 6.0
    static let stepSpacing = 3.0
    static let dimToken = "fieldBorder"
    /// The last index of the colour scale (`effortLevel0` to `effortLevel4`).
    static let lastColour = Tokens.effortColors.count - 1
}

/// A level bar (ruling G11): green at the low end, blue at the normal step, red at the high
/// end. The steps up to and including `level` (from 0) are filled, the rest are dim.
public struct EffortBar: View {
    let level: Int
    let count: Int
    let label: String?

    public init(level: Int, count: Int = 5, label: String? = nil) {
        self.level = level
        self.count = count
        self.label = label
    }

    /// The step count used for drawing: at least 1.
    nonisolated static func steps(_ count: Int) -> Int { max(count, 1) }

    /// `level` clamped to the steps of the bar.
    nonisolated static func clampedLevel(_ level: Int, count: Int) -> Int {
        min(max(level, 0), steps(count) - 1)
    }

    /// The colour index (0...4) of step `step` in a bar of `count` steps: the first step is
    /// green (0), the middle blue (2), the last red (4). A bar of one step is green.
    public nonisolated static func colourIndex(step: Int, count: Int) -> Int {
        let count = steps(count)
        guard count > 1 else { return 0 }
        let step = min(max(step, 0), count - 1)
        let scaled = Double(step) * Double(EffortBarMetrics.lastColour) / Double(count - 1)
        return Int(scaled.rounded())
    }

    nonisolated static func isFilled(step: Int, level: Int, count: Int) -> Bool {
        step <= clampedLevel(level, count: count)
    }

    nonisolated static func accessibilityValue(level: Int, count: Int) -> String {
        "level \(clampedLevel(level, count: count) + 1) of \(steps(count))"
    }

    public var body: some View {
        let total = Self.steps(count)
        HStack(spacing: Tokens.Spacing.s) {
            HStack(spacing: EffortBarMetrics.stepSpacing) {
                ForEach(0..<total, id: \.self) { step in
                    Capsule()
                        .fill(
                            Self.isFilled(step: step, level: level, count: total)
                                ? Color.av.effortLevel(Self.colourIndex(step: step, count: total))
                                : Color.av.named(EffortBarMetrics.dimToken)
                        )
                        .frame(
                            width: EffortBarMetrics.stepWidth, height: EffortBarMetrics.stepHeight)
                }
            }
            .fixedSize()
            if let label {
                Text(label)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? "Effort")
        .accessibilityValue(Self.accessibilityValue(level: level, count: total))
    }
}

#Preview("EffortBar · Dark") {
    PreviewPanel(scheme: .dark) { EffortBarGallery().pageCard() }
}

#Preview("EffortBar · Light") {
    PreviewPanel(scheme: .light) { EffortBarGallery().pageCard() }
}

private struct EffortBarGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(0..<5, id: \.self) { level in
                EffortBar(level: level, label: "Effort \(level + 1)")
            }
            EffortBar(level: 2, count: 3, label: "Three steps")
        }
    }
}
