import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The "Local log" card of the Data tab. The button is only there when the log is
/// older than the newest seal. Cancel is the window's default button.
struct LogMarksSection: View {
    let log: LogMarksModel
    /// What the open window shows; it is what gets accepted.
    @State private var shown: [LogMarkRefusal]?

    var body: some View {
        SectionCard("Local log") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                HStack(spacing: Tokens.Spacing.l) {
                    Text(log.statusText)
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Tokens.Spacing.m)
                    if log.needsPerson {
                        Button("Go on from this log") {
                            guard !log.isWorking else { return }
                            shown = log.reply?.refused
                        }
                        .buttonStyle(.destructivePill(busy: log.isWorking))
                    }
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
                if let error = log.error { ResultLine(text: error, tone: .failure) }
            }
        }
        .task { await log.refresh() }
        .alert(
            LogMarksModel.confirmTitle,
            isPresented: Binding(get: { shown != nil }, set: { if !$0 { shown = nil } }),
            presenting: shown
        ) { items in
            Button("Go on from this log", role: .destructive) {
                Task { await log.accept(items) }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { items in
            Text(LogMarksModel.confirmMessage(items))
        }
    }
}
