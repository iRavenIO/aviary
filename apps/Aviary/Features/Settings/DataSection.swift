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
                    .buttonStyle(.destructivePill(busy: clear.isWorking))
                    .disabled(endedCount == 0 && !clear.isWorking)
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
                // G9: the step while it works, then one line that says what happened.
                if let status = clear.statusText {
                    if let tone = clear.resultTone {
                        ResultLine(text: status, tone: tone.resultLineTone)
                    } else {
                        Text(status)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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

extension ActionTone {
    /// The tone of the shared result line for a model's tone: a notice is drawn as neutral.
    var resultLineTone: ResultLine.Tone {
        switch self {
        case .success: .success
        case .failure: .failure
        case .notice: .neutral
        }
    }
}
