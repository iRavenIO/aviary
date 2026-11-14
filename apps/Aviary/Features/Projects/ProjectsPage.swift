import AviaryDesignSystem
import SwiftUI

/// The Projects page in its empty state (spec 5.22). The Add Project action is hidden in the
/// first version: nothing could be added without the daemon.
struct ProjectsPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            PageHeader(title: "Projects")
            EmptyState(
                message: Text("Projects appear here after their first run, or add one now."))
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }
}
