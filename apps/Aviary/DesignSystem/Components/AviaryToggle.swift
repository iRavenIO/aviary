import SwiftUI

/// The sizes and steps the switch of the refresh reads (Preen's `ToggleCapsule`).
enum ToggleMetrics {
    // Spec is silent: Preen's switch is 38 by 22 pt with the knob 2 pt inside the track.
    static let trackWidth = 38.0
    static let trackHeight = 22.0
    static let knobInset = 2.0
    static let borderWidth = 1.0
    // Spec is silent: Preen's focus ring, 2 pt, 3 pt outside the track (as the pill buttons).
    static let focusRingWidth = PillButtonMetrics.focusRingWidth
    static let focusRingOutset = PillButtonMetrics.focusRingOutset
    static let disabledOpacity = PillButtonMetrics.disabledOpacity
    static let labelSpacing = Tokens.Spacing.s
    static let duration = Tokens.Motion.hover

    static var knobSize: Double { trackHeight - 2 * knobInset }
    /// How far the knob sits from the centre of the track, to either side.
    static var knobTravel: Double { (trackWidth - trackHeight) / 2 }
}

/// What the switch shows in one state, apart from the drawing. Tests read it.
struct ToggleLook: Equatable {
    var isOn: Bool
    var enabled = true
    var reduceMotion = false

    /// The accent when on; the field border's grey when off, so the white knob stays visible
    /// in both appearances.
    var trackToken: String { isOn ? "accent" : "fieldBorder" }
    var knobOffset: Double { isOn ? ToggleMetrics.knobTravel : -ToggleMetrics.knobTravel }
    var opacity: Double { enabled ? 1 : ToggleMetrics.disabledOpacity }
    /// The duration of the knob's slide; nil under Reduce Motion.
    var slideDuration: Double? { reduceMotion ? nil : ToggleMetrics.duration }
    var accessibilityValue: String { isOn ? "On" : "Off" }
}

/// The switch of the refresh: a capsule track, the accent when on, a sliding knob and the
/// focus ring. Use it as `Toggle("Allow network", isOn: $on).toggleStyle(.aviary)`. The label
/// stays and the control reads as a switch with the value On or Off.
public struct AviaryToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        return Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
        }
        .buttonStyle(ToggleButtonStyle(isOn: isOn))
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(ToggleLook(isOn: isOn).accessibilityValue)
    }
}

extension ToggleStyle where Self == AviaryToggleStyle {
    /// The capsule switch of the refresh.
    public static var aviary: Self { AviaryToggleStyle() }
}

/// Draws the label and the track inside a button, so a click on either toggles and the
/// keyboard focus works as on any button.
private struct ToggleButtonStyle: ButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        ToggleTrackBody(configuration: configuration, isOn: isOn)
    }
}

private struct ToggleTrackBody: View {
    let configuration: ButtonStyleConfiguration
    let isOn: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var look: ToggleLook {
        ToggleLook(isOn: isOn, enabled: enabled, reduceMotion: reduceMotion)
    }

    private var track: some View {
        ZStack {
            Capsule().fill(Color.av.named(look.trackToken))
            // No colour literal (spec 4.1): the knob takes the dark appearance's text colour,
            // which is near white, in both appearances.
            Circle()
                .fill(Color.av.textPrimary)
                .environment(\.colorScheme, .dark)
                .frame(width: ToggleMetrics.knobSize, height: ToggleMetrics.knobSize)
                .offset(x: look.knobOffset)
        }
        .frame(width: ToggleMetrics.trackWidth, height: ToggleMetrics.trackHeight)
        .overlay(Capsule().strokeBorder(Color.av.separator, lineWidth: ToggleMetrics.borderWidth))
        .overlay(
            Capsule()
                .strokeBorder(Color.av.focusRing, lineWidth: ToggleMetrics.focusRingWidth)
                .padding(-ToggleMetrics.focusRingOutset)
                .opacity(focused && enabled ? 1 : 0)
        )
        .animation(.av(ToggleMetrics.duration, reduceMotion: reduceMotion), value: isOn)
    }

    var body: some View {
        HStack(spacing: ToggleMetrics.labelSpacing) {
            configuration.label
                .avTextStyle("body")
                .foregroundStyle(Color.av.textPrimary)
            track
        }
        .contentShape(Rectangle())
        .opacity(look.opacity)
        .focusEffectDisabled()
    }
}

#Preview("Toggle · Dark") {
    PreviewPanel(scheme: .dark) { AviaryToggleGallery().pageCard() }
}

#Preview("Toggle · Light") {
    PreviewPanel(scheme: .light) { AviaryToggleGallery().pageCard() }
}

private struct AviaryToggleGallery: View {
    @State private var network = true
    @State private var advisor = false

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Toggle("Allow network", isOn: $network).toggleStyle(.aviary)
            Toggle("Advisor", isOn: $advisor).toggleStyle(.aviary)
            Toggle("Locked", isOn: .constant(true)).toggleStyle(.aviary).disabled(true)
        }
    }
}
