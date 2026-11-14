import AviaryDesignSystem
import SwiftUI

/// Spec 5.2 with the first-version rulings (Q12): header, search field, filter chips and the
/// empty state. The New Run button is hidden. Static: no daemon, no data.
struct RunsPage: View {
    @State private var query = ""
    @State private var filter = "All"

    // Spec 5.2: All, Active (n), Review (n), Completed, Failed; n is 0 without runs.
    private let filters = ["All", "Active (0)", "Review (0)", "Completed", "Failed"]

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            HStack(spacing: Tokens.Spacing.m) {
                PageHeader(title: "Runs")
                Spacer(minLength: Tokens.Spacing.m)
                HStack(spacing: Tokens.Spacing.s) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Color.av.textTertiary)
                    TextField("Search runs…", text: $query)
                        .textFieldStyle(.plain)
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                }
                .padding(.horizontal, Tokens.Spacing.m)
                .frame(width: 260, height: 32)
                .background(
                    Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill)
                )
                .accessibilityLabel("Search runs")
            }

            FilterChips(
                options: filters.map { (id: $0, title: $0) }, selection: $filter)

            EmptyState(
                message: Text("No runs yet. Open Terminal, go to a project folder and run ")
                    + Text("claude").font(Font.av(Tokens.textStyle("mono")))
                    + Text("."))
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }
}
