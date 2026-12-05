import Foundation
import SwiftUI

/// The sizes and steps the cost mark reads.
enum ModelCostMarkMetrics {
    // Spec is silent: a faint fill of the level colour; the text stays in the text colour,
    // because the effort colours of the light appearance stay under 4.5 to 1 as text on a card.
    static let fillOpacity = 0.10
    static let borderWidth = 1.0
    static let dotSize = 6.0
    static let horizontalPadding = Tokens.Spacing.s - ComponentMetrics.tightPadding
    static let verticalPadding = ComponentMetrics.tightPadding
    /// The upper ends of levels 0 to 3; a factor at or above the last is level 4.
    static let levelBounds = [1.5, 3.0, 6.0, 12.0]
}

/// A small capsule that says how much a model costs against the cheapest one: "1x", "2.5x",
/// "10x". Its colour runs from green (cheap) to red (dear) on the effort scale.
public struct ModelCostMark: View {
    let factor: Double

    public init(factor: Double) { self.factor = factor }

    /// The factor as shown: whole numbers without a fraction, else one decimal. A factor below
    /// 1 or not finite gives "1x".
    public nonisolated static func text(factor: Double) -> String {
        guard factor.isFinite, factor >= 1 else { return "1x" }
        let rounded = (factor * 10).rounded() / 10
        let format = rounded == rounded.rounded() ? "%.0fx" : "%.1fx"
        return String(format: format, locale: Locale(identifier: "en_US_POSIX"), rounded)
    }

    /// The colour step 0...4: under 1.5 is 0, under 3 is 1, under 6 is 2, under 12 is 3, else
    /// 4. A factor that is not finite counts as the cheapest.
    public nonisolated static func level(factor: Double) -> Int {
        guard factor.isFinite else { return 0 }
        return ModelCostMarkMetrics.levelBounds.firstIndex { factor < $0 }
            ?? ModelCostMarkMetrics.levelBounds.count
    }

    nonisolated static func accessibilityLabel(factor: Double) -> String {
        let shown = text(factor: factor)
        guard shown != "1x" else { return "Costs the same as the cheapest model" }
        return "Costs \(shown.dropLast()) times the cheapest model"
    }

    public var body: some View {
        let colour = Color.av.effortLevel(Self.level(factor: factor))
        HStack(spacing: Tokens.Spacing.xs) {
            Circle()
                .fill(colour)
                .frame(width: ModelCostMarkMetrics.dotSize, height: ModelCostMarkMetrics.dotSize)
            Text(Self.text(factor: factor))
                .avTextStyle("caption")
                .monospacedDigit()
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, ModelCostMarkMetrics.horizontalPadding)
        .padding(.vertical, ModelCostMarkMetrics.verticalPadding)
        .background(Capsule().fill(colour.opacity(ModelCostMarkMetrics.fillOpacity)))
        .overlay(Capsule().strokeBorder(colour, lineWidth: ModelCostMarkMetrics.borderWidth))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(factor: factor))
    }
}

#Preview("ModelCostMark · Dark") {
    PreviewPanel(scheme: .dark) { ModelCostMarkGallery().pageCard() }
}

#Preview("ModelCostMark · Light") {
    PreviewPanel(scheme: .light) { ModelCostMarkGallery().pageCard() }
}

private struct ModelCostMarkGallery: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach([1, 2, 2.5, 5, 10, 20], id: \.self) { ModelCostMark(factor: $0) }
        }
    }
}
