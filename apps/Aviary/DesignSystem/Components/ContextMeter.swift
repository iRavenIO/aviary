import SwiftUI

/// A thin bar for the use of a model's window, with the tokens used of the window's size and
/// the percent. When the agent reported nothing it shows an empty, labelled bar.
public struct ContextMeter: View {
    /// From 0 to 1; nil when not reported.
    let fraction: Double?
    /// For example "12.4K of 200K tokens"; nil when not reported.
    let detail: String?
    /// For example "6%"; nil when not reported.
    let percent: String?
    let emptyLabel: String

    public init(
        fraction: Double?, detail: String?, percent: String?, emptyLabel: String = "Not reported"
    ) {
        self.fraction = fraction
        self.detail = detail
        self.percent = percent
        self.emptyLabel = emptyLabel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context window")
                    .font(Font.av(Tokens.textStyle("bodyStrong")))
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                if let percent {
                    Text(percent)
                        .font(Font.av(Tokens.textStyle("bodyStrong")))
                        .foregroundStyle(Color.av.textPrimary)
                }
            }
            bar
            Text(detail ?? emptyLabel)
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context window")
        .accessibilityValue(spoken)
    }

    private var spoken: String {
        guard let detail, let percent else { return emptyLabel }
        return "\(detail), \(percent)"
    }

    private var bar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.av.bgRaised)
                if let fraction, fraction > 0 {
                    Capsule()
                        .fill(Color.av.accentChart)
                        .frame(width: max(Tokens.Spacing.xs, proxy.size.width * fraction))
                }
            }
        }
        .frame(height: Tokens.Spacing.s)
    }
}

#Preview("ContextMeter · Dark") {
    PreviewPanel(scheme: .dark) {
        ContextMeter(fraction: 0.06, detail: "12.4K of 200K tokens", percent: "6%")
    }
}

#Preview("ContextMeter · Light") {
    PreviewPanel(scheme: .light) {
        ContextMeter(fraction: nil, detail: nil, percent: nil)
    }
}
