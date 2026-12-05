import SwiftUI

/// The kinds of pill button of the design refresh (plan section 3.1). Primary: the one main
/// action of a page, on the violet gradient. Secondary: another action of the same size.
/// Destructive: an action that removes something. Chip: a small choice among a few.
public enum PillButtonKind: String, Sendable, CaseIterable {
    case primary, secondary, destructive, chip
}

/// The sizes and steps every pill button reads.
enum PillButtonMetrics {
    static let radius = Tokens.Radius.capsule
    static let borderWidth = 1.0
    // Spec is silent: Preen's focus ring, 2 pt, 3 pt outside the pill.
    static let focusRingWidth = 2.0
    static let focusRingOutset = 3.0
    // Spec is silent: Preen's disabled strength and press scale.
    static let disabledOpacity = 0.4
    static let pressScale = 0.985
    // Spec is silent: the light of the gradient under the pointer and its shade when pressed.
    static let hoverBrightness = 0.06
    static let pressBrightness = -0.08
    // Spec is silent: the glow under the main action, as Preen's.
    static let glowRadius = 9.0
    static let glowRadiusHover = 14.0
    static let glowOffset = 3.0
    // Spec is silent: the faint and the stronger red behind a destructive action.
    static let destructiveFill = 0.16
    static let destructiveFillHover = 0.26
    static let destructiveBorder = 0.5

    static func textStyle(_ kind: PillButtonKind) -> String {
        kind == .chip ? "caption" : "bodyStrong"
    }

    static func horizontalPadding(_ kind: PillButtonKind) -> Double {
        kind == .chip ? Tokens.Spacing.s : Tokens.Spacing.l
    }

    static func verticalPadding(_ kind: PillButtonKind) -> Double {
        kind == .chip ? Tokens.Spacing.xs : Tokens.Spacing.xs + ComponentMetrics.tightPadding
    }

    static func spinnerSize(_ kind: PillButtonKind) -> ControlSize {
        kind == .chip ? .mini : .small
    }
}

/// What a pill button shows in one state, apart from the drawing. Tests read it.
struct PillButtonLook: Equatable {
    var kind: PillButtonKind
    var selected = false
    var busy = false
    var enabled = true
    var pressed = false
    var reduceMotion = false

    /// The label stays in the view and in the accessibility tree; while busy it is drawn
    /// clear, so the button keeps its width and VoiceOver still reads its name.
    var labelDrawn: Bool { !busy }
    var labelInAccessibility: Bool { true }
    var showsSpinner: Bool { busy }
    /// A busy button takes no second click.
    var takesClick: Bool { enabled && !busy }
    var opacity: Double { enabled ? 1 : PillButtonMetrics.disabledOpacity }
    var scale: Double { pressed && !reduceMotion ? PillButtonMetrics.pressScale : 1 }
}

/// The pill button style of the refresh. Use the static members: `.primaryPill`,
/// `.secondaryPill`, `.destructivePill`, `.chip`, and their `busy:` forms.
public struct AviaryPillButtonStyle: ButtonStyle {
    let kind: PillButtonKind
    let selected: Bool
    let busy: Bool

    public init(kind: PillButtonKind, selected: Bool = false, busy: Bool = false) {
        self.kind = kind
        self.selected = selected
        self.busy = busy
    }

    public func makeBody(configuration: Configuration) -> some View {
        PillButtonBody(configuration: configuration, kind: kind, selected: selected, busy: busy)
    }
}

extension ButtonStyle where Self == AviaryPillButtonStyle {
    /// The one main action of a page, on the violet gradient.
    public static var primaryPill: Self { AviaryPillButtonStyle(kind: .primary) }
    public static func primaryPill(busy: Bool) -> Self {
        AviaryPillButtonStyle(kind: .primary, busy: busy)
    }
    /// Another action of the same size.
    public static var secondaryPill: Self { AviaryPillButtonStyle(kind: .secondary) }
    public static func secondaryPill(busy: Bool) -> Self {
        AviaryPillButtonStyle(kind: .secondary, busy: busy)
    }
    /// An action that removes something.
    public static var destructivePill: Self { AviaryPillButtonStyle(kind: .destructive) }
    public static func destructivePill(busy: Bool) -> Self {
        AviaryPillButtonStyle(kind: .destructive, busy: busy)
    }
    /// A small choice among a few; `selected` marks the chosen one.
    public static var chip: Self { AviaryPillButtonStyle(kind: .chip) }
    public static func chip(selected: Bool, busy: Bool = false) -> Self {
        AviaryPillButtonStyle(kind: .chip, selected: selected, busy: busy)
    }
}

private struct PillButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: PillButtonKind
    let selected: Bool
    let busy: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    private var look: PillButtonLook {
        PillButtonLook(
            kind: kind, selected: selected, busy: busy, enabled: enabled,
            pressed: configuration.isPressed, reduceMotion: reduceMotion)
    }

    private var foreground: Color {
        switch kind {
        // Text on the violet is the light text of the dark appearance in both (see `label`).
        case .primary, .secondary: Color.av.textPrimary
        case .destructive: Color.av.degraded
        case .chip: selected ? Color.av.textPrimary : Color.av.textSecondary
        }
    }

    @ViewBuilder private var fill: some View {
        let shape = Capsule()
        switch kind {
        case .primary:
            shape.fill(
                LinearGradient(
                    colors: [Color.av.accent, Color.av.accentChart], startPoint: .topLeading,
                    endPoint: .bottomTrailing)
            )
            .brightness(
                configuration.isPressed
                    ? PillButtonMetrics.pressBrightness
                    : (hovered ? PillButtonMetrics.hoverBrightness : 0))
        case .secondary:
            ZStack {
                shape.fill(Color.av.bgRaised)
                shape.fill(Color.av.rowHover).opacity(hovered ? 1 : 0)
            }
        case .destructive:
            shape.fill(
                Color.av.degraded.opacity(
                    hovered
                        ? PillButtonMetrics.destructiveFillHover : PillButtonMetrics.destructiveFill
                ))
        case .chip:
            shape.fill(
                selected ? Color.av.accentSelected : (hovered ? Color.av.rowHover : Color.clear))
        }
    }

    private var border: Color {
        switch kind {
        case .primary, .chip: Color.clear
        case .secondary: Color.av.separator
        case .destructive: Color.av.degraded.opacity(PillButtonMetrics.destructiveBorder)
        }
    }

    @ViewBuilder private var label: some View {
        let styled = configuration.label
            .avTextStyle(PillButtonMetrics.textStyle(kind))
            .lineLimit(1)
            .foregroundStyle(look.labelDrawn ? foreground : Color.clear)
        if kind == .primary {
            // No colour literal (spec 4.1): the label on the violet takes the dark
            // appearance's text colour, which is near white, in both appearances.
            styled.environment(\.colorScheme, .dark)
        } else {
            styled
        }
    }

    @ViewBuilder private var spinner: some View {
        let view = ProgressView()
            .controlSize(PillButtonMetrics.spinnerSize(kind))
            .accessibilityHidden(true)
        if kind == .primary {
            view.environment(\.colorScheme, .dark)
        } else {
            view
        }
    }

    var body: some View {
        label
            .padding(.horizontal, PillButtonMetrics.horizontalPadding(kind))
            .padding(.vertical, PillButtonMetrics.verticalPadding(kind))
            .overlay {
                if look.showsSpinner { spinner }
            }
            .background { fill }
            .overlay(Capsule().strokeBorder(border, lineWidth: PillButtonMetrics.borderWidth))
            .overlay(
                Capsule()
                    .strokeBorder(Color.av.focusRing, lineWidth: PillButtonMetrics.focusRingWidth)
                    .padding(-PillButtonMetrics.focusRingOutset)
                    .opacity(focused && enabled ? 1 : 0)
            )
            .shadow(
                color: kind == .primary && enabled ? Color.av.glow : Color.clear,
                radius: hovered ? PillButtonMetrics.glowRadiusHover : PillButtonMetrics.glowRadius,
                y: PillButtonMetrics.glowOffset
            )
            .contentShape(Capsule())
            .scaleEffect(look.scale)
            .opacity(look.opacity)
            .allowsHitTesting(look.takesClick)
            .onHover { hovered = $0 }
            .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
            .animation(
                .av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: configuration.isPressed
            )
            .focusEffectDisabled()
    }
}

#Preview("Buttons · Dark") {
    PreviewPanel(scheme: .dark) { AviaryButtonsGallery() }
}

#Preview("Buttons · Light") {
    PreviewPanel(scheme: .light) { AviaryButtonsGallery() }
}

private struct AviaryButtonsGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(spacing: Tokens.Spacing.s) {
                Button("Start a run") {}.buttonStyle(.primaryPill)
                Button("Build the base image") {}.buttonStyle(.primaryPill(busy: true))
                Button("Refresh") {}.buttonStyle(.secondaryPill)
                Button("Remove") {}.buttonStyle(.destructivePill)
                Button("Disabled") {}.buttonStyle(.primaryPill).disabled(true)
            }
            HStack(spacing: Tokens.Spacing.xs) {
                Button("All") {}.buttonStyle(.chip(selected: true))
                Button("Active") {}.buttonStyle(.chip)
                Button("Failed") {}.buttonStyle(.chip(selected: false, busy: true))
            }
        }
    }
}
