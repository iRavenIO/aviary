import SwiftUI

// `Color.av.<token>` reads the named colour asset of the same name from this module's
// resource bundle (Colors.xcassets). Property names equal the token names of Tokens.swift;
// NamedColorTests resolves every token name in both appearances. View code never writes a
// colour literal.

extension Color {
    /// The Aviary colour tokens.
    public static var av: AviaryColors { AviaryColors() }
}

public struct AviaryColors: Sendable {
    /// Any colour token by name, for tokens chosen at run time (timeline types, states).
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
    public var accentHover: Color { named("accentHover") }
    public var accentPressed: Color { named("accentPressed") }
    /// Text and icons on the accent.
    public var onAccent: Color { named("onAccent") }
    /// The orange of a small shape: a tick, a switch that is on, progress, the icon of the chosen
    /// place.
    public var mark: Color { named("mark") }
    /// A link or a word that takes a click.
    public var link: Color { named("link") }
    /// The ground of the chosen place, tab, segment, filter or row. The word on it is
    /// `textPrimary` in semibold, a quiet word `textSecondary`.
    public var chosen: Color { named("chosen") }
    public var relaxed: Color { named("relaxed") }
    public var degraded: Color { named("degraded") }

    // Surfaces inside a card, plain buttons and the ground behind a dialog
    public var info: Color { named("info") }
    public var field: Color { named("field") }
    public var well: Color { named("well") }
    public var quiet: Color { named("quiet") }
    public var quietHover: Color { named("quietHover") }
    public var scrim: Color { named("scrim") }

    // The frame
    public var rowHover: Color { named("rowHover") }
    /// Every field has a border and a focus ring.
    public var fieldBorder: Color { named("fieldBorder") }
    public var focusRing: Color { named("focusRing") }

    /// A part of a chart, a meter or the map, strongest first.
    public func data(_ part: DataPart) -> Color { named(part.token) }
    /// The word, the icon or the mark of a kind, and the quiet ground behind it.
    public func kindWord(_ kind: CategoryKind) -> Color { named(kind.wordToken) }
    public func kindGround(_ kind: CategoryKind) -> Color { named(kind.groundToken) }

    // 4.3 states
    public var statePaused: Color { named("statePaused") }
    public var stateCompleted: Color { named("stateCompleted") }
    public var stateFailed: Color { named("stateFailed") }
    public var stateInterrupted: Color { named("stateInterrupted") }
    public var stateRunning: Color { named("stateRunning") }
    public var errorWord: Color { named("errorWord") }

    /// The colour of a run's state: the icon.
    public func state(_ state: RunState) -> Color { named(state.token) }

    /// The mark of an event type on a lane, and the icon or the word of its badge.
    public func mark(of type: TimelineType) -> Color { named(type.markToken) }

    /// Foreground for a posture tone: neutral text, `relaxed` or `degraded`.
    public func tone(_ tone: PostureTone) -> Color {
        switch tone {
        case .neutral: textSecondary
        case .relaxed: relaxed
        case .degraded: degraded
        }
    }
}

extension View {
    /// The shadow of what floats over a page, and of nothing else (`Tokens.FloatShadow`).
    public func floatingShadow() -> some View {
        let ink = Tokens.FloatShadow.color
        return shadow(
            color: Color(
                .sRGB, red: Double(ink.red) / 255, green: Double(ink.green) / 255,
                blue: Double(ink.blue) / 255, opacity: Tokens.FloatShadow.opacity),
            radius: Tokens.FloatShadow.radius, y: Tokens.FloatShadow.y)
    }
}

extension Font {
    /// A text style of `Tokens.textStyles` as a SwiftUI font. A display style is Schibsted
    /// Grotesk; without its file it is the bold font of the system.
    public static func av(_ style: TextStyleToken) -> Font {
        if style.display,
            let font = DisplayFont.bold(size: style.size, tabularDigits: style.tabularDigits)
        {
            return Font(font)
        }
        let weight: Font.Weight =
            switch style.weight {
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            case .bold: .bold
            }
        var font = Font.system(
            size: style.size, weight: weight, design: style.monospaced ? .monospaced : .default)
        if style.tabularDigits { font = font.monospacedDigit() }
        return font
    }

    /// The font of a small symbol that stands alone, by a size of `Tokens.SymbolSize`.
    public static func av(symbol size: Double) -> Font { .system(size: size, weight: .semibold) }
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
