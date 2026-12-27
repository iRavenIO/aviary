import Foundation
import SwiftUI

/// A small quiet badge that says how much a model costs against the cheapest one: "1x", "2.5x",
/// "10x". The number says it, so it has no colour of its own.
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

    nonisolated static func accessibilityLabel(factor: Double) -> String {
        let shown = text(factor: factor)
        guard shown != "1x" else { return "Costs the same as the cheapest model" }
        return "Costs \(shown.dropLast()) times the cheapest model"
    }

    public var body: some View {
        Text(Self.text(factor: factor))
            .avTextStyle("badge")
            .foregroundStyle(Color.av.textSecondary)
            .monospacedDigit()
            .lineLimit(1)
            .badgeFrame(Color.av.quiet)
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
