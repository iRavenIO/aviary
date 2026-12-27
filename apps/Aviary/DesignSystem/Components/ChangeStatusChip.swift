import SwiftUI

/// Icon and words per 4.3, beside the run state and never merged into it. What waits for the
/// person stands out in the text's strong colour. It is no link: a click on the row opens it.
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
        HStack(spacing: Tokens.Spacing.xs) {
            if let symbol = status.symbol {
                Image(systemName: symbol)
            }
            Text(
                ComponentText.changeText(
                    status, toReview: toReview, applied: applied, automatically: automatically)
            )
            .lineLimit(1)
        }
        .avTextStyle("caption")
        .foregroundStyle(status.isHighlighted ? Color.av.textPrimary : Color.av.textSecondary)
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
