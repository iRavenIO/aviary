import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Data card of the Settings page (ruling H6): the number of ended runs and the space they
/// use, and "Delete all ended runs". A window asks first; Cancel is its default button. Images
/// are deleted on the Images page, so this card does not name them.
struct DataSection: View {
    let runs: [RunSummary]
    let clear: ClearRunsModel
    @State private var confirming = false

    private var endedCount: Int { ClearRunsModel.endedRuns(runs).count }

    var body: some View {
        SectionCard("Data") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                HStack(spacing: Tokens.Spacing.l) {
                    Text(ClearRunsModel.summary(runs))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Tokens.Spacing.m)
                    Button("Delete all ended runs") {
                        guard !clear.isWorking else { return }
                        confirming = true
                    }
                    .disabled(endedCount == 0 || clear.isWorking)
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
                if let status = clear.statusText {
                    Text(status)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Active runs are never deleted. Images are deleted on the Images page.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .alert(ClearRunsModel.confirmTitle(endedCount), isPresented: $confirming) {
            Button("Delete", role: .destructive) {
                // The list as it is when the person confirms; the model sends only ended runs.
                let snapshot = runs
                Task { await clear.clear(snapshot) }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(ClearRunsModel.confirmMessage(endedCount))
        }
    }
}
