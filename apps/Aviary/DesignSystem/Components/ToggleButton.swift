import SwiftUI

/// A button that stays down: a thing that is shown or not, on or off, in a row of buttons. On it
/// stands on `chosen`, as every chosen thing; off it is a plain button. Use it as
/// `Toggle("Console", isOn: $shown).toggleStyle(.aviaryButton)`. For a setting use the switch,
/// `.aviary`.
public struct AviaryToggleButtonStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        return Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
        }
        .buttonStyle(AviaryPillButtonStyle(kind: .secondary, selected: isOn))
        .accessibilityRemoveTraits([.isButton, .isSelected])
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(ToggleLook(isOn: isOn).accessibilityValue)
    }
}

extension ToggleStyle where Self == AviaryToggleButtonStyle {
    /// The button that stays down.
    public static var aviaryButton: Self { AviaryToggleButtonStyle() }
}

#Preview("ToggleButton · Dark") {
    PreviewPanel(scheme: .dark) { ToggleButtonGallery() }
}

#Preview("ToggleButton · Light") {
    PreviewPanel(scheme: .light) { ToggleButtonGallery() }
}

private struct ToggleButtonGallery: View {
    @State private var console = true
    @State private var device = false

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Toggle("Console", isOn: $console).toggleStyle(.aviaryButton)
            Toggle("Phone size", isOn: $device).toggleStyle(.aviaryButton)
        }
    }
}
