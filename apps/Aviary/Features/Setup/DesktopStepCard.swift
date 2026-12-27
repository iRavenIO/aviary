import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The sign-in step "Use Aviary from Claude Desktop". A switch, on at first,
/// the files it changes, and one button that does it. Nothing is written before the button.
struct DesktopStepCard: View {
    let model: DesktopStepModel
    @Environment(\.closedKeys) private var closed

    var body: some View {
        if let lock = closed.off(.desktopSSH) {
            ClosedValue(lock.value, note: lock.by)
        } else {
            open
        }
    }

    private var open: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Toggle(
                DesktopStepModel.title,
                isOn: Binding(get: { model.wantsOn }, set: { model.wantsOn = $0 })
            )
            .toggleStyle(.aviaryRow)
            .disabled(model.isWorking || model.alreadyEnabled)
            Text(model.detail)
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = model.failure {
                ResultLine(text: failure, tone: .failure)
            }
            if let after = model.afterLine {
                Text(after)
                    .avStyle("body").foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .task { model.markShown() }
    }
}
