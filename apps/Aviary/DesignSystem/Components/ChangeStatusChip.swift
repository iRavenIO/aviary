import SwiftUI

/// Icon and words per 4.3, beside the run state and never merged into it. The pending chip
/// is drawn in the accent colour.
public struct ChangeStatusChip: View {
    let status: ChangeStatus
    let toReview: Int
    let applied: Int
    let automatically: Bool

    public init(
        _ status: ChangeStatus, toReview: Int = 0, applied: Int = 0, automatically: Bool = false
    ) {
        self.status = status
        self.toReview = toReview
        self.applied = applied
        self.automatically = automatically
    }

    public var body: some View {
        let colour = status.usesAccent ? Color.av.accent : Color.av.textSecondary
        HStack(spacing: Tokens.Spacing.xs) {
            if let symbol = status.symbol {
                Image(systemName: symbol)
            }
            Text(
                ComponentText.changeText(
                    status, toReview: toReview, applied: applied, automatically: automatically))
        }
        .font(Font.av(Tokens.textStyle("caption")))
        .foregroundStyle(colour)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            ComponentText.changeSpoken(
                status, toReview: toReview, applied: applied, automatically: automatically))
    }
}

#Preview("ChangeStatusChip · Dark") {
    PreviewPanel(scheme: .dark) { ChangeStatusChipGallery() }
}

#Preview("ChangeStatusChip · Light") {
    PreviewPanel(scheme: .light) { ChangeStatusChipGallery() }
}

private struct ChangeStatusChipGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ChangeStatusChip(.none)
            ChangeStatusChip(.pending, toReview: 12)
            ChangeStatusChip(.partial, toReview: 3, applied: 9)
            ChangeStatusChip(.applied, applied: 12)
            ChangeStatusChip(.applied, applied: 12, automatically: true)
            ChangeStatusChip(.discarded)
            ChangeStatusChip(.direct, applied: 12)
        }
    }
}
