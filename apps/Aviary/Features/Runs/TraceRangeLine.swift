import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The selected span of time, in words, with "Show all". Every tab of the run's page shows it
/// while a range is selected: one range limits them all.
struct TraceRangeLine: View {
    let range: TraceTimeRange?
    let onShowAll: () -> Void

    var body: some View {
        if let range {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: "clock")
                    .font(.av(symbol: Tokens.SymbolSize.regular))
                    .foregroundStyle(Color.av.textTertiary)
                    .accessibilityHidden(true)
                Text(verbatim: "Showing \(range.text())")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Showing only \(range.text())")
                Button("Show all", action: onShowAll)
                    .buttonStyle(.secondaryPill)
                    .fixedSize()
                    .accessibilityHint("Shows the whole time of the run again")
                Spacer(minLength: 0)
            }
        }
    }
}
