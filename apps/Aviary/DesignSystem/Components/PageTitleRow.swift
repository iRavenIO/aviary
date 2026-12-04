import SwiftUI

/// The first row of a page (ruling G4): the title in the `title` style, an optional line under
/// it, and an optional view at the right end, such as a state badge.
public struct PageTitleRow<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let trailing: Trailing

    public init(_ title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(title)
                    .avTextStyle("title")
                    .foregroundStyle(Color.av.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .avTextStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Tokens.Spacing.m)
            trailing
        }
    }
}

extension PageTitleRow where Trailing == EmptyView {
    public init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) { EmptyView() }
    }
}

#Preview("PageTitleRow · Dark") {
    PreviewPanel(scheme: .dark) {
        PageTitleRow("Dashboard", subtitle: "2 runs now") {
            StateBadge("Running", tone: Color.av.stateRunning)
        }
    }
}

#Preview("PageTitleRow · Light") {
    PreviewPanel(scheme: .light) { PageTitleRow("Settings", subtitle: "Version 0.1.0") }
}
