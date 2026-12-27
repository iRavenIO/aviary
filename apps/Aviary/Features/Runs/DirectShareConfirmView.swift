import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The confirmation before a Direct mount.
struct DirectShareConfirmView: View {
    let folder: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    static let width: CGFloat = 460

    @Environment(\.dialogWords) private var words
    @State private var gate = ReadingGate()

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            Text(verbatim: words(DirectShareConfirmation.title(folder: folder)))
                .avStyle("dialogTitle")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.av.errorWord)
                        .accessibilityHidden(true)
                    Text(verbatim: words(DirectShareConfirmation.body(folder: folder)))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                note(DirectShareConfirmation.symlinkNote)
                note(DirectShareConfirmation.protectedNote)
            }
            AccessAnswers {
                Button(words(DirectShareConfirmation.cancelTitle), action: onCancel)
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                // The widest choice of a run: only a click gives it.
                GuardedAnswerButton(
                    title: words(DirectShareConfirmation.confirmTitle), allows: true, gate: gate,
                    action: onConfirm)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(Tokens.Spacing.xl)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.av.bgPopover)
        .reads(gate, needsKey: true)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: words(text))
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
