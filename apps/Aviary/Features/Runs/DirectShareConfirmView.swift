import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The confirmation before a Direct mount (spec 3.11, shared folder plan W6).
struct DirectShareConfirmView: View {
    let folder: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    static let width: CGFloat = 460

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            Text(verbatim: DirectShareConfirmation.title(folder: folder))
                .avStyle("title")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Group {
                Text(verbatim: DirectShareConfirmation.body(folder: folder))
                Text(verbatim: DirectShareConfirmation.symlinkNote)
                Text(verbatim: DirectShareConfirmation.protectedNote)
            }
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Tokens.Spacing.s) {
                Spacer(minLength: Tokens.Spacing.s)
                Button(DirectShareConfirmation.cancelTitle, action: onCancel)
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                Button(DirectShareConfirmation.confirmTitle, action: onConfirm)
                    .buttonStyle(.primaryPill)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Tokens.Spacing.l)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.av.bgWindow)
    }
}
