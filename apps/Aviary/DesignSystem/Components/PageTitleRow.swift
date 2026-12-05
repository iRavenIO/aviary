import SwiftUI

/// The sizes the page top reads (design refresh plan, section 3.3).
enum PageTitleMetrics {
    static let titleStyle = "pageTitle"
    static let subtitleStyle = "pageSubtitle"
    static let lineSpacing = Tokens.Spacing.xs
    static let actionSpacing = Tokens.Spacing.s
}

/// The first row of a page (ruling G4, design refresh plan section 3.3): the large title in
/// the `pageTitle` style, an optional line under it in `pageSubtitle`, and the actions at the
/// top right, such as a state badge or pill buttons.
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
        // The actions sit on the title's first baseline, at the top right.
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: PageTitleMetrics.lineSpacing) {
                Text(title)
                    .avTextStyle(PageTitleMetrics.titleStyle)
                    .foregroundStyle(Color.av.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .avTextStyle(PageTitleMetrics.subtitleStyle)
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Tokens.Spacing.m)
            HStack(spacing: PageTitleMetrics.actionSpacing) { trailing }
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
            Button("Start a run") {}.buttonStyle(.primaryPill)
        }
        .pageColumn()
    }
}

#Preview("PageTitleRow · Light") {
    PreviewPanel(scheme: .light) {
        PageTitleRow("Settings", subtitle: "Version 0.1.0").pageColumn()
    }
}
