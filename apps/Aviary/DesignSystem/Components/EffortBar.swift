import SwiftUI

/// The sizes the effort bar reads.
enum EffortBarMetrics {
    // A step is a small capsule of 12 by 8 pt, 3 pt apart, so five steps and
    // the word fit in the session panel's Effort picker.
    static let stepWidth = Tokens.Spacing.m
    static let stepHeight = Tokens.Spacing.s
    static let stepSpacing = 3.0
    static let fillToken = DataPart.first.token
    static let dimToken = "fieldBorder"
}

/// One step of the bar: filled, or only its outline, so the level can be read without a colour.
struct EffortStep: View {
    let filled: Bool

    var body: some View {
        Capsule()
            .fill(filled ? Color.av.named(EffortBarMetrics.fillToken) : Color.clear)
            .overlay {
                if !filled {
                    Capsule().strokeBorder(
                        Color.av.named(EffortBarMetrics.dimToken), lineWidth: 1)
                }
            }
            .frame(width: EffortBarMetrics.stepWidth, height: EffortBarMetrics.stepHeight)
    }
}

/// A level bar. The steps up to and including `level` (from 0) are filled, all in one
/// colour, the rest are outlines, and the level stands beside them in words.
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

    nonisolated static func isFilled(step: Int, level: Int, count: Int) -> Bool {
        step <= clampedLevel(level, count: count)
    }

    nonisolated static func accessibilityValue(level: Int, count: Int) -> String {
        "level \(clampedLevel(level, count: count) + 1) of \(steps(count))"
    }

    /// The words beside the steps: the effort's own name, or the step as a number.
    nonisolated static func words(level: Int, count: Int, label: String?) -> String {
        label ?? "Level \(clampedLevel(level, count: count) + 1) of \(steps(count))"
    }

    public var body: some View {
        let total = Self.steps(count)
        HStack(spacing: Tokens.Spacing.s) {
            HStack(spacing: EffortBarMetrics.stepSpacing) {
                ForEach(0..<total, id: \.self) { step in
                    EffortStep(filled: Self.isFilled(step: step, level: level, count: total))
                }
            }
            .fixedSize()
            Text(verbatim: Self.words(level: level, count: total, label: label))
                .avTextStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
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
