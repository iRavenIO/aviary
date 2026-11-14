import AviaryDesignSystem
import SwiftUI

/// The Settings page, static in M0. The controls and "Open config.yaml" arrive with the
/// configuration forms (M6).
struct SettingsPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            PageHeader(title: "Settings")
            // Spec 5.16 intro, Aviary names (ADR 0001). Spec is silent on an empty state: the
            // intro sentence is shown, without the sentences about controls that do not exist yet.
            EmptyState(
                message: Text(
                    "Settings edits the Global level of the configuration, ~/.aviary/config.yaml, so the CLI, the daemon and the file always agree."
                ))
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }
}
