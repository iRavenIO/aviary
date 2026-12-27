import SwiftUI

/// The sizes and steps the switch reads.
enum ToggleMetrics {
    // The switch is 38 by 22 pt with the knob 2 pt inside the track.
    static let trackWidth = 38.0
    static let trackHeight = 22.0
    static let knobInset = 2.0
    static let borderWidth = 1.0
    static let focusRingWidth = FocusRingMetrics.width
    static let labelSpacing = Tokens.Spacing.s
    static let duration = Tokens.Motion.hover

    /// How far the place for a click reaches over the track, above and below: 32 pt in all.
    static var clickOutset: Double { (Tokens.Control.height - trackHeight) / 2 }

    static var knobSize: Double { trackHeight - 2 * knobInset }
    /// How far the knob sits from the centre of the track, to either side.
    static var knobTravel: Double { (trackWidth - trackHeight) / 2 }
}

/// What the switch shows in one state, apart from the drawing. Tests read it.
struct ToggleLook: Equatable {
    var isOn: Bool
    var enabled = true
    var reduceMotion = false
    var increasedContrast = false

    /// `mark` when on; the ground of a field when off, so off is quieter than on.
    var trackToken: String { isOn ? "mark" : "field" }
    /// The knob is the card's ground on `mark`: white on light, dark on dark. Off it is grey.
    var knobToken: String { isOn ? "bgCard" : "fieldBorder" }
    var knobOffset: Double { isOn ? ToggleMetrics.knobTravel : -ToggleMetrics.knobTravel }
    var opacity: Double {
        PillButtonLook(kind: .secondary, enabled: enabled, increasedContrast: increasedContrast)
            .opacity
    }
    /// The edge shows where the switch is when it is off; Increase Contrast gives both one.
    var lineToken: String? {
        if increasedContrast { return "textPrimary" }
        return isOn ? nil : "fieldBorder"
    }
    /// The duration of the knob's slide; nil under Reduce Motion.
    var slideDuration: Double? { reduceMotion ? nil : ToggleMetrics.duration }
    var accessibilityValue: String { isOn ? "On" : "Off" }
}

/// The switch of the app: a capsule track, `mark` when on, a sliding knob and the
/// focus ring. Use it as `Toggle("Allow network", isOn: $on).toggleStyle(.aviary)`. The label
/// stays and the control reads as a switch with the value On or Off. In a card or a panel a switch
/// is a row: `.toggleStyle(.aviaryRow)`.
public struct AviaryToggleStyle: ToggleStyle {
    let isRow: Bool

    /// `isRow` puts the words at the left and the switch at the right inner edge, in a row that is
    /// at least 32 pt high.
    public init(isRow: Bool = false) { self.isRow = isRow }

    public func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        return Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
        }
        .buttonStyle(ToggleButtonStyle(isOn: isOn, isRow: isRow))
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(ToggleLook(isOn: isOn).accessibilityValue)
    }
}

extension ToggleStyle where Self == AviaryToggleStyle {
    /// The capsule switch of the app.
    public static var aviary: Self { AviaryToggleStyle() }
    /// A row of settings: the words at the left, the switch at the right.
    public static var aviaryRow: Self { AviaryToggleStyle(isRow: true) }
}

/// Draws the label and the track inside a button, so a click on either toggles and the
/// keyboard focus works as on any button.
private struct ToggleButtonStyle: ButtonStyle {
    let isOn: Bool
    let isRow: Bool

    func makeBody(configuration: Configuration) -> some View {
        ToggleTrackBody(configuration: configuration, isOn: isOn, isRow: isRow)
    }
}

private struct ToggleTrackBody: View {
    let configuration: ButtonStyleConfiguration
    let isOn: Bool
    let isRow: Bool
    private var reading = ControlReading()

    init(configuration: ButtonStyleConfiguration, isOn: Bool, isRow: Bool) {
        self.configuration = configuration
        self.isOn = isOn
        self.isRow = isRow
    }

    private var look: ToggleLook {
        ToggleLook(
            isOn: isOn, enabled: reading.enabled, reduceMotion: reading.reduceMotion,
            increasedContrast: reading.increasedContrast)
    }

    private var track: some View {
        ZStack {
            Capsule().fill(Color.av.named(look.trackToken))
            // The pointer: the same light layer as on a row.
            if reading.hovered { Capsule().fill(Color.av.rowHover) }
            Circle()
                .fill(Color.av.named(look.knobToken))
                .frame(width: ToggleMetrics.knobSize, height: ToggleMetrics.knobSize)
                .offset(x: look.knobOffset)
        }
        .frame(width: ToggleMetrics.trackWidth, height: ToggleMetrics.trackHeight)
        .overlay {
            if let line = look.lineToken {
                Capsule().strokeBorder(Color.av.named(line), lineWidth: ToggleMetrics.borderWidth)
            }
        }
        .controlFocusRing(Capsule(), shown: reading.focused)
        .animation(.av(ToggleMetrics.duration, reduceMotion: reading.reduceMotion), value: isOn)
        .animation(reading.animation, value: reading.hovered)
    }

    var body: some View {
        HStack(spacing: ToggleMetrics.labelSpacing) {
            configuration.label
                .avTextStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: isRow)
            if isRow { Spacer(minLength: Tokens.Spacing.s) }
            track
        }
        .frame(minHeight: isRow ? Tokens.Control.height : nil)
        .contentShape(Rectangle().inset(by: isRow ? 0 : -ToggleMetrics.clickOutset))
        .opacity(look.opacity)
        .onHover { reading.setPointer(inside: $0) }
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
            Toggle("Open at login", isOn: $network).toggleStyle(.aviaryRow)
        }
    }
}
