import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The base image picker (owner's review of 6 December 2026, B3): one row per base image the
/// daemon can build, each with one line that says what it holds. The recommended one carries a
/// "Recommended" tag and is selected before the person picks. The Images page and setup step 3
/// show the same picker.
struct BaseImagePicker: View {
    let choices: [BaseImageChoice]
    @Binding var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(choices) { choice in row(choice) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Base image")
    }

    private func row(_ choice: BaseImageChoice) -> some View {
        let chosen = choice.id == selection
        return Button {
            selection = choice.id
        } label: {
            HStack(alignment: .top, spacing: Tokens.Spacing.s) {
                Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(chosen ? Color.av.accent : Color.av.textSecondary)
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(choice.title)
                            .avStyle("bodyStrong")
                            .foregroundStyle(Color.av.textPrimary)
                        if choice.recommended {
                            Text("Recommended")
                                .avStyle("caption")
                                .foregroundStyle(Color.av.stateCompleted)
                        }
                    }
                    Text(choice.detail)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(Tokens.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                chosen ? Color.av.bgRaised : Color.clear,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityLabel(
            "\(choice.title)\(choice.recommended ? ", recommended" : ""). \(choice.detail)")
    }
}
