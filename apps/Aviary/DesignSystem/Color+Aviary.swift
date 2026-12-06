import SwiftUI

// `Color.av.<token>` reads the named colour asset of the same name from this module's
// resource bundle (Colors.xcassets). Property names equal the token names of Tokens.swift;
// NamedColorTests resolves every token name in both appearances. View code never writes a
// colour literal (spec 4.1).

extension Color {
    /// The Aviary colour tokens.
    public static var av: AviaryColors { AviaryColors() }
}

public struct AviaryColors: Sendable {
    /// Any colour token by name, for tokens chosen at run time (agent colours, timeline
    /// types, status squares).
    public func named(_ token: String) -> Color {
        Color(token, bundle: .module)
    }

    // 4.2
    public var bgWindow: Color { named("bgWindow") }
    public var bgSidebar: Color { named("bgSidebar") }
    public var bgCard: Color { named("bgCard") }
    public var bgRaised: Color { named("bgRaised") }
    public var bgPopover: Color { named("bgPopover") }
    public var separator: Color { named("separator") }
    public var textPrimary: Color { named("textPrimary") }
    public var textSecondary: Color { named("textSecondary") }
    public var textTertiary: Color { named("textTertiary") }
    public var accent: Color { named("accent") }
    public var accentSelected: Color { named("accentSelected") }
    public var accentMuted: Color { named("accentMuted") }
    public var accentChart: Color { named("accentChart") }
    public var relaxed: Color { named("relaxed") }
    public var degraded: Color { named("degraded") }

    // The world map (amendment C40)
    public var mapLand: Color { named("mapLand") }
    public var mapBorder: Color { named("mapBorder") }
    public var mapDot: Color { named("mapDot") }

    // The frame of the design refresh (plan section 3.1, Preen's values)
    public var glow: Color { named("glow") }
    public var glowFaint: Color { named("glowFaint") }
    public var sidebarTint: Color { named("sidebarTint") }
    public var cardShadow: Color { named("cardShadow") }
    public var edge: Color { named("edge") }
    public var edgeFaint: Color { named("edgeFaint") }
    /// The soft light along the top edge of a card, as Preen draws it.
    public var edgeGradient: LinearGradient {
        LinearGradient(colors: [edge, edgeFaint], startPoint: .top, endPoint: .bottom)
    }
    public var rowHover: Color { named("rowHover") }
    public var selection: Color { named("selection") }
    /// Ruling G11: every field has a border and a focus ring.
    public var fieldBorder: Color { named("fieldBorder") }
    public var focusRing: Color { named("focusRing") }

    /// A category tint. A tint means a category, never a status.
    public func tint(_ tint: CategoryTint) -> Color { named(tint.tokenName) }

    /// The step of the effort bar (ruling G11), clamped to 0...4.
    public func effortLevel(_ level: Int) -> Color { named(Tokens.effortLevel(level).name) }

    // 4.3 states
    public var statePaused: Color { named("statePaused") }
    public var stateCompleted: Color { named("stateCompleted") }
    public var stateFailed: Color { named("stateFailed") }
    public var stateInterrupted: Color { named("stateInterrupted") }
    public var stateRunning: Color { named("stateRunning") }
    public var runningPillText: Color { named("runningPillText") }
    public var runningPillBackground: Color { named("runningPillBackground") }
    public var errorWord: Color { named("errorWord") }

    // 4.3 agents
    public var agentClaudeCode: Color { named("agentClaudeCode") }
    public var agentCodex: Color { named("agentCodex") }
    public var agentDroid: Color { named("agentDroid") }

    /// Colour of a custom agent from its `#RRGGBB` value (spec 12.1). A value outside the
    /// palette of 4.3 is drawn as given, since the colour field accepts any hex colour.
    public func agent(hex: String) -> Color {
        if let token = Tokens.allColors.first(where: {
            $0.name.hasPrefix("agent") && $0.dark.caseInsensitiveCompare(hex) == .orderedSame
        }) {
            return named(token.name)
        }
        // Spec is silent: a hex value outside the palette has no asset; it is used as is.
        let color = HexColor(hex)
        return Color(
            .sRGB, red: Double(color.red) / 255, green: Double(color.green) / 255,
            blue: Double(color.blue) / 255, opacity: 1)
    }

    // 4.3 timeline types
    public func badgeBackground(_ type: TimelineType) -> Color { named(type.badgeBackgroundToken) }
    public func badgeText(_ type: TimelineType) -> Color { named(type.badgeTextToken) }
    /// Swimlane colour; nil for types that have none of their own.
    public func lane(_ type: TimelineType) -> Color? {
        type.laneColor == nil ? nil : named(type.laneToken)
    }
    public var laneToolFailed: Color { named("laneToolFailed") }
    public var laneAdvisor: Color { named("laneAdvisor") }

    /// Square or symbol colour for a run state; the agent colour when the state takes it.
    public func square(for state: RunState, agent: Color) -> Color {
        state.squareToken.map(named) ?? agent
    }

    /// Foreground for a posture tone: neutral text, `relaxed` or `degraded`.
    public func tone(_ tone: PostureTone) -> Color {
        switch tone {
        case .neutral: textSecondary
        case .relaxed: relaxed
        case .degraded: degraded
        }
    }
}

extension Font {
    /// Typography style of spec 4.4 as a SwiftUI font. Uppercase and tracking are applied
    /// by the view (`TextStyleToken.uppercase`, `.tracking`).
    public static func av(_ style: TextStyleToken) -> Font {
        let weight: Font.Weight =
            switch style.weight {
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            case .bold: .bold
            }
        let design: Font.Design =
            style.monospaced ? .monospaced : (style.rounded ? .rounded : .default)
        var font = Font.system(size: style.size, weight: weight, design: design)
        if style.tabularDigits { font = font.monospacedDigit() }
        return font
    }
}

extension Animation {
    /// The frame's motion for a duration of `Tokens.Motion`, or no animation when Reduce
    /// Motion is on. Views pass `@Environment(\.accessibilityReduceMotion)`.
    public static func av(_ duration: Double, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: duration)
    }
}

extension Tokens {
    public static func textStyle(_ name: String) -> TextStyleToken {
        guard let style = textStyles.first(where: { $0.name == name }) else {
            preconditionFailure("Unknown text style \(name)")
        }
        return style
    }
}

extension AviaryColors {
    /// The resource bundle that holds Colors.xcassets (read by NamedColorTests).
    public static var resourceBundle: Bundle { .module }
}
