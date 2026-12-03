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
                Text(verbatim: "Showing \(range.text())")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityLabel("Showing only \(range.text())")
                Button("Show all", action: onShowAll)
                    .controlSize(.small)
                Spacer(minLength: 0)
            }
        }
    }
}
