import SwiftUI

/// The kinds of pill button. Primary: the one main action of a view, on the accent.
/// Secondary: another action of the same size. Quiet: an action that stays in the background.
/// Destructive: an action that removes something, quiet but for its word. Chip: a small choice among a few.
public enum PillButtonKind: String, Sendable, CaseIterable {
    case primary, secondary, quiet, destructive, chip
}

/// The sizes and steps every pill button reads.
enum PillButtonMetrics {
    static let radius = Tokens.Radius.capsule
    static let borderWidth = 1.0
    // The disabled strength and the press scale.
    static let disabledOpacity = 0.4
    static let disabledOpacityIncreasedContrast = 0.6
    static let pressScale = 0.985
    // The red behind a destructive action under the pointer and while pressed.
    static let destructiveHover = 0.12
    static let destructivePressed = 0.2
    // A chip is drawn 26 pt high. Its place for a click is the full 32.
    static let chipHeight = Tokens.Spacing.xl + ComponentMetrics.tightPadding

    static func textStyle(_ kind: PillButtonKind) -> String {
        kind == .chip ? "caption" : "bodyStrong"
    }

    static func horizontalPadding(_ kind: PillButtonKind) -> Double {
        switch kind {
        // Four filters stand in the column of the run list.
        case .chip: Tokens.Spacing.s
        case .quiet: Tokens.Spacing.m
        default: Tokens.Spacing.l
        }
    }

    /// The least height; a larger text makes the button higher.
    static func height(_ kind: PillButtonKind) -> Double {
        kind == .chip ? chipHeight : Tokens.Control.height
    }

    /// How far the place for a click reaches over the drawing, above and below.
    static func clickOutset(_ kind: PillButtonKind) -> Double {
        (Tokens.Control.height - height(kind)) / 2
    }

    static func spinnerSize(_ kind: PillButtonKind) -> Double {
        kind == .chip ? Tokens.SymbolSize.regular : Tokens.SymbolSize.large
    }
}

/// What a pill button shows in one state, apart from the drawing. Tests read it.
struct PillButtonLook: Equatable {
    var kind: PillButtonKind
    var selected = false
    var busy = false
    var enabled = true
    var hovered = false
    var pressed = false
    var reduceMotion = false
    var increasedContrast = false

    /// The label stays in the view and in the accessibility tree; while busy it is drawn
    /// clear, so the button keeps its width and VoiceOver still reads its name.
    var labelDrawn: Bool { !busy }
    var labelInAccessibility: Bool { true }
    var showsSpinner: Bool { busy }
    /// A busy button takes no second click.
    var takesClick: Bool { enabled && !busy }
    /// The main action that cannot be taken yet is a quiet plate with a word that can be read, not
    /// a faded accent. A busy one keeps its accent: its work is the main thing now.
    var waits: Bool { kind == .primary && !enabled && !busy }
    var opacity: Double {
        if enabled || waits { return 1 }
        return increasedContrast
            ? PillButtonMetrics.disabledOpacityIncreasedContrast : PillButtonMetrics.disabledOpacity
    }
    var scale: Double { pressed && !reduceMotion ? PillButtonMetrics.pressScale : 1 }

    var textToken: String {
        if waits { return "textTertiary" }
        if kind == .primary { return "onAccent" }
        return kind == .destructive && !selected ? "degraded" : "textPrimary"
    }

    /// The ground, as a colour token and its strength; nil for none. Only the main action stands
    /// on the accent; what is chosen stands on `chosen`.
    var fill: (token: String, opacity: Double)? {
        if waits { return ("quiet", 1) }
        if kind == .primary {
            if pressed { return ("accentPressed", 1) }
            return (hovered ? "accentHover" : "accent", 1)
        }
        if selected { return ("chosen", 1) }
        switch kind {
        case .destructive:
            if pressed { return ("degraded", PillButtonMetrics.destructivePressed) }
            return hovered ? ("degraded", PillButtonMetrics.destructiveHover) : ("quiet", 1)
        case .quiet:
            return pressed || hovered ? ("quietHover", 1) : nil
        case .primary, .secondary, .chip:
            return (pressed || hovered ? "quietHover" : "quiet", 1)
        }
    }

    /// The line around the button; nil for none.
    var lineToken: String? {
        if waits { return increasedContrast ? "textSecondary" : nil }
        if kind == .primary { return increasedContrast ? "textPrimary" : nil }
        if selected {
            if increasedContrast { return "textPrimary" }
            if pressed { return "textSecondary" }
            return hovered ? "fieldBorder" : nil
        }
        switch kind {
        // The word alone is in the colour of danger: a ring would be the loudest mark of the page.
        case .destructive: return increasedContrast ? "degraded" : nil
        case .secondary:
            if increasedContrast { return "textSecondary" }
            return pressed ? "fieldBorder" : "separator"
        case .primary, .quiet, .chip:
            if increasedContrast { return "textSecondary" }
            return pressed ? "fieldBorder" : nil
        }
    }
}

/// The pill button style. Use the static members: `.primaryPill`, `.secondaryPill`, `.quietPill`,
/// `.destructivePill`, `.chip`, and their `busy:` forms. A busy button keeps its width and takes no
/// click, but a key can still press it: its action has to ignore a second start.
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
    /// The one main action of a page, on the accent.
    public static var primaryPill: Self { AviaryPillButtonStyle(kind: .primary) }
    public static func primaryPill(busy: Bool) -> Self {
        AviaryPillButtonStyle(kind: .primary, busy: busy)
    }
    /// Another action of the same size.
    public static var secondaryPill: Self { AviaryPillButtonStyle(kind: .secondary) }
    public static func secondaryPill(busy: Bool) -> Self {
        AviaryPillButtonStyle(kind: .secondary, busy: busy)
    }
    /// An action that stays in the background: no ground until the pointer is on it.
    public static var quietPill: Self { AviaryPillButtonStyle(kind: .quiet) }
    public static func quietPill(busy: Bool) -> Self {
        AviaryPillButtonStyle(kind: .quiet, busy: busy)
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
    private var reading = ControlReading()

    init(
        configuration: ButtonStyleConfiguration, kind: PillButtonKind, selected: Bool, busy: Bool
    ) {
        self.configuration = configuration
        self.kind = kind
        self.selected = selected
        self.busy = busy
    }

    private var look: PillButtonLook {
        PillButtonLook(
            kind: kind, selected: selected, busy: busy, enabled: reading.enabled,
            hovered: reading.hovered && !busy, pressed: reading.pressed(configuration.isPressed),
            reduceMotion: reading.reduceMotion, increasedContrast: reading.increasedContrast)
    }

    var body: some View {
        let look = look
        let text = Color.av.named(look.textToken)
        configuration.label
            .avTextStyle(PillButtonMetrics.textStyle(kind))
            .fontWeight(kind == .chip ? (selected ? .semibold : .medium) : nil)
            .lineLimit(1)
            .foregroundStyle(look.labelDrawn ? text : Color.clear)
            .padding(.horizontal, PillButtonMetrics.horizontalPadding(kind))
            .padding(.vertical, ComponentMetrics.tightPadding)
            .frame(minHeight: PillButtonMetrics.height(kind))
            .overlay {
                if look.showsSpinner {
                    WorkingRing(
                        side: PillButtonMetrics.spinnerSize(kind), reduceMotion: look.reduceMotion
                    )
                    .foregroundStyle(text)
                }
            }
            .background {
                if let fill = look.fill {
                    Capsule().fill(Color.av.named(fill.token).opacity(fill.opacity))
                }
            }
            .overlay {
                if let line = look.lineToken {
                    Capsule().strokeBorder(
                        Color.av.named(line), lineWidth: PillButtonMetrics.borderWidth)
                }
            }
            .controlFocusRing(Capsule(), shown: reading.focused)
            .contentShape(Rectangle().inset(by: -PillButtonMetrics.clickOutset(kind)))
            .scaleEffect(look.scale)
            .opacity(look.opacity)
            .allowsHitTesting(look.takesClick)
            .onHover { reading.setPointer(inside: $0) }
            // Not when work starts or ends: the word and the ring would show through each other.
            .animation(reading.animation, value: look.hovered)
            .animation(reading.animation, value: look.pressed)
            .animation(reading.animation, value: look.selected)
            .focusEffectDisabled()
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(busy ? "Working" : "")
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
                Button("Later") {}.buttonStyle(.quietPill)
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
