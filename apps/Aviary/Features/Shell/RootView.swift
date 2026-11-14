import AviaryDesignSystem
import SwiftUI

/// The main window (spec 5.1): a NavigationSplitView with the sidebar and one content column.
/// The content column is a NavigationStack; M0 has list pages only, no detail pages.
struct RootView: View {
    @State private var selection: SidebarPage = .runs

    var body: some View {
        NavigationSplitView {
            SidebarView(selection: $selection)
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
        } detail: {
            NavigationStack {
                Group {
                    switch selection {
                    case .runs: RunsPage()
                    case .projects: ProjectsPage()
                    case .settings: SettingsPage()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.av.bgWindow)
            }
        }
        // Spec 4.5: main window 1280 x 800 at first launch (set by the scene), minimum 1024 x 680.
        .frame(minWidth: 1024, minHeight: 680)
    }
}

extension View {
    /// Applies a typography style of spec 4.4 by name: font, upper case and tracking.
    func avStyle(_ name: String) -> some View {
        let style = Tokens.textStyle(name)
        return
            self
            .font(Font.av(style))
            .textCase(style.uppercase ? .uppercase : nil)
            .tracking(style.tracking)
    }
}

/// Page title in the `title` style, padded like the content area (spec 4.5).
struct PageHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .avStyle("title")
            .foregroundStyle(Color.av.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A centred empty state: one message, no action (the actions of spec 5.22 belong to
/// pages that M0 hides, or to buttons that would do nothing yet).
struct EmptyState: View {
    let message: Text

    var body: some View {
        message
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(Tokens.Spacing.contentPadding)
    }
}
