import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// What Sift left out, under the tool results row of the Parts.
struct ContextSiftNote: View {
    let line: String

    var body: some View {
        Text(verbatim: line)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, Tokens.Spacing.m + Tokens.Spacing.s)
            .accessibilityLabel(line)
    }
}

/// The suggestion about tool results, with Apply when the project can take it.
struct ContextSiftSuggestion: View {
    let model: ContextSiftModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            Text(ContextSiftText.title)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            switch model.offer {
            case .none: EmptyView()
            case .apply:
                note(ContextSiftText.offer)
                Button(ContextSiftText.apply) { Task { await model.apply() } }
                    .buttonStyle(.secondaryPill(busy: model.isApplying))
                    .disabled(model.isApplying)
                    .accessibilityLabel(ContextSiftText.applyLabel)
            case .locked(let policy):
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
                    Image(systemName: "lock")
                        .foregroundStyle(Color.av.textSecondary)
                        .accessibilityHidden(true)
                    note(ContextSiftText.locked(policy))
                }
                .accessibilityElement(children: .combine)
            case .applied:
                ResultLine(text: ContextSiftText.applied, tone: .success)
            }
            if let error = model.error { ResultLine(text: error, tone: .failure) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, Tokens.Spacing.xs)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
