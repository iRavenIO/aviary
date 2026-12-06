import Foundation

// Design tokens of specification sections 4.1 to 4.5 and 4.7. This file holds data only and
// imports no UI framework, so the token generator and the tests can read it. Every colour
// is a named asset with an Any and a Dark appearance (4.1); view code never writes a colour
// literal and reads colours through `Color.av` (Color+Aviary.swift).

// MARK: - Hex colours and contrast

/// An sRGB colour with 8-bit components, written and read as `#RRGGBB`.
public struct HexColor: Sendable, Hashable {
    public let red: Int
    public let green: Int
    public let blue: Int

    public init(red: Int, green: Int, blue: Int) {
        self.red = min(max(red, 0), 255)
        self.green = min(max(green, 0), 255)
        self.blue = min(max(blue, 0), 255)
    }

    /// Reads `#RRGGBB`. A malformed literal is a programming error in this file.
    public init(_ hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = Int(digits, radix: 16) else {
            preconditionFailure("Invalid colour literal \(hex)")
        }
        self.init(red: (value >> 16) & 0xFF, green: (value >> 8) & 0xFF, blue: value & 0xFF)
    }

    /// `#RRGGBB`, upper case.
    public var hex: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }

    /// WCAG 2 relative luminance.
    public var luminance: Double {
        func channel(_ value: Int) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// WCAG 2 contrast ratio between two colours, from 1 to 21.
    public static func contrast(_ a: HexColor, _ b: HexColor) -> Double {
        let la = a.luminance
        let lb = b.luminance
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// This colour at `opacity` over `background`, rounded to 8 bits per channel.
    public func over(_ background: HexColor, opacity: Double) -> HexColor {
        func mix(_ f: Int, _ b: Int) -> Int {
            Int((Double(f) * opacity + Double(b) * (1 - opacity)).rounded())
        }
        return HexColor(
            red: mix(red, background.red), green: mix(green, background.green),
            blue: mix(blue, background.blue))
    }

    /// Scales every channel by `1 - amount` (amount 0 keeps the colour, 1 gives black).
    public func darkened(by amount: Double) -> HexColor {
        func scale(_ v: Int) -> Int { Int((Double(v) * (1 - amount)).rounded()) }
        return HexColor(red: scale(red), green: scale(green), blue: scale(blue))
    }
}

// MARK: - Colour tokens

/// One named colour asset: a hex value for the Dark and the Any (light) appearance.
public struct ColorToken: Sendable, Hashable {
    public let name: String
    public let dark: String
    public let light: String
    public let usedFor: String
    /// Opacity of the Dark value, 0 to 1. Solid (1) unless a layered fill of section 3.1 of
    /// the design refresh plan needs less.
    public let darkAlpha: Double
    /// Opacity of the Any (light) value, 0 to 1.
    public let lightAlpha: Double

    public init(
        name: String, dark: String, light: String, usedFor: String, darkAlpha: Double = 1,
        lightAlpha: Double = 1
    ) {
        self.name = name
        self.dark = dark
        self.light = light
        self.usedFor = usedFor
        self.darkAlpha = darkAlpha
        self.lightAlpha = lightAlpha
    }

    /// True when both values are solid. Only solid tokens are text or text backgrounds.
    public var isOpaque: Bool { darkAlpha == 1 && lightAlpha == 1 }

    public var darkColor: HexColor { HexColor(dark) }
    public var lightColor: HexColor { HexColor(light) }
}

/// Preen's category tints, with Preen's names and values (design refresh plan, section 3.1).
/// A tint means a category, never a status.
public enum CategoryTint: String, Sendable, CaseIterable {
    case pink, orange, brown, blue, sky, cyan, teal, indigo, violet, purple, slate, amber

    /// The value in both appearances.
    public var hex: String {
        switch self {
        case .pink: "#EC4899"
        case .orange: "#F97316"
        case .brown: "#B7793F"
        case .blue: "#3B82F6"
        case .sky: "#0EA5E9"
        case .cyan: "#06B6D4"
        case .teal: "#14B8A6"
        case .indigo: "#6366F1"
        case .violet: "#8B5CF6"
        case .purple: "#A855F7"
        case .slate: "#64748B"
        case .amber: "#F5A524"
        }
    }

    /// The asset name: `tint` and the capitalised case name, such as `tintPink`.
    public var tokenName: String { "tint" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

// MARK: - Timeline types (4.3)

/// A swimlane (4.3 table, "Swimlane" column; section 5 lanes).
public enum TimelineLane: String, Sendable, CaseIterable {
    case input = "Input"
    case model = "Model"
    case tools = "Tools"
}

/// A timeline event type: uppercase badge on a tinted capsule, a solid swimlane colour and
/// an SF Symbol for the inspector.
public struct TimelineType: Sendable, Hashable {
    /// Upper case badge word.
    public let word: String
    /// Camel-case stem used in colour token names.
    public let stem: String
    public let badgeBackgroundDark: String
    public let badgeTextDark: String
    /// Solid swimlane colour, or nil when the type has none of its own (PROCESS, FILE, NET
    /// nest under their tool; GAP and ALERT span all lanes).
    public let laneColor: String?
    /// Lane, or nil for the types that are nested or span all lanes.
    public let lane: TimelineLane?
    public let symbol: String
    /// Badge colours are fixed in both appearances (ALERT is a solid red badge).
    public let fixedInBothAppearances: Bool

    public var badgeBackgroundToken: String { "badge\(stem)Background" }
    public var badgeTextToken: String { "badge\(stem)Text" }
    public var laneToken: String { "lane\(stem)" }

    /// Light appearance, by the rule of spec 4.3: the badge background is the badge text
    /// colour at 14% opacity on white, and the text is darkened until the contrast with
    /// that background reaches 4.5:1.
    public var badgeColorsLight: (background: String, text: String) {
        if fixedInBothAppearances { return (badgeBackgroundDark, badgeTextDark) }
        // Spec is silent: the 14% tint is taken from the dark-appearance text colour, not
        // from the darkened text, so the rule is not circular.
        let source = HexColor(badgeTextDark)
        let background = source.over(HexColor("#FFFFFF"), opacity: 0.14)
        var amount = 0.0
        var text = source
        while HexColor.contrast(text, background) < 4.5 && amount < 1 {
            amount += 0.01
            text = source.darkened(by: amount)
        }
        return (background.hex, text.hex)
    }
}

/// Failure colour of a TOOL segment in the swimlane strip (4.3).
public let toolFailedLaneColor = "#F14E4F"

/// Colour of a mark in the Advisor lane (amendment C45), dark and light appearance.
public let advisorLaneColorDark = "#2FB5A4"
public let advisorLaneColorLight = "#178273"

// MARK: - Run states (4.3)

public enum RunState: String, Sendable, CaseIterable {
    case queued, starting, running, paused, completed, failed, interrupted

    /// The word beside the status square.
    public var word: String {
        switch self {
        case .queued: "Queued"
        case .starting: "Starting"
        case .running: "Running"
        case .paused: "Paused"
        case .completed: "Completed"
        case .failed: "Failed"
        case .interrupted: "Interrupted"
        }
    }

    /// SF Symbol beside the word; nil for Starting, which shows a small spinner.
    public var symbol: String? {
        switch self {
        case .queued: "hourglass"
        case .starting: nil
        case .running: "checkmark.circle"
        case .paused: "pause.circle"
        case .completed: "checkmark"
        case .failed: "xmark"
        case .interrupted: "stop.circle"
        }
    }

    public var showsSpinner: Bool { self == .starting }

    /// Hollow square (stroke 1.5 pt) for Queued and Starting; filled otherwise.
    public var squareIsHollow: Bool { self == .queued || self == .starting }

    /// Starting pulses slowly.
    public var squarePulses: Bool { self == .starting }

    /// Colour token of the square, or nil when it takes the agent's colour.
    public var squareToken: String? {
        switch self {
        case .queued, .starting, .running: nil
        case .paused: "statePaused"
        case .completed: "stateCompleted"
        case .failed: "stateFailed"
        case .interrupted: "stateInterrupted"
        }
    }

    /// Colour token of the symbol; only Running's checkmark is coloured (green, 4.3).
    public var symbolToken: String? { self == .running ? "stateRunning" : nil }
}

/// Reasons shown beside Queued (4.3).
public enum QueueReason: String, Sendable, CaseIterable {
    case memory = "memory"
    case macOSSlot = "macOS slot"
    case imageBuild = "image build"
}

// MARK: - Change status (4.3)

public enum ChangeStatus: String, Sendable, CaseIterable {
    case none, pending, partial, applied, discarded, direct

    public var symbol: String? {
        switch self {
        case .none: nil
        case .pending, .partial: "doc.badge.clock"
        case .applied: "checkmark.circle"
        case .discarded: "trash"
        case .direct: "pencil.line"
        }
    }

    /// The pending chip is drawn in the accent colour (4.3).
    public var usesAccent: Bool { self == .pending }

    /// Chip text. `toReview` and `applied` are change counts; `automatically` selects
    /// "Applied automatically 12".
    public func chipText(toReview: Int = 0, applied: Int = 0, automatically: Bool = false)
        -> String
    {
        switch self {
        case .none: "No changes"
        case .pending: "\(toReview) to review"
        case .partial: "\(applied) applied · \(toReview) to review"
        case .applied: automatically ? "Applied automatically \(applied)" : "Applied \(applied)"
        case .discarded: "Discarded"
        case .direct: "Written directly · \(applied)"
        }
    }
}

// MARK: - Posture (4.3)

/// How a posture segment is coloured: the colour only repeats the word.
public enum PostureTone: String, Sendable {
    case neutral, relaxed, degraded
}

public struct PostureChoice: Sendable, Hashable {
    public let word: String
    public let symbol: String
    public let tone: PostureTone

    public init(word: String, symbol: String, tone: PostureTone) {
        self.word = word
        self.symbol = symbol
        self.tone = tone
    }
}

public enum PostureChoices {
    public static let filesCopy = PostureChoice(
        word: "Copy of project", symbol: "doc.on.doc", tone: .neutral)
    public static let filesDirect = PostureChoice(
        word: "Direct: writes your folder", symbol: "pencil.line", tone: .relaxed)

    public static func networkAllowlist(rules: Int) -> PostureChoice {
        PostureChoice(
            word: "Allowlist · \(rules) \(rules == 1 ? "rule" : "rules")",
            symbol: "lock.shield", tone: .neutral)
    }
    public static let networkOpen = PostureChoice(
        word: "Open, monitored", symbol: "globe", tone: .relaxed)

    public static let guestUserAgent = PostureChoice(
        word: "User agent", symbol: "person", tone: .neutral)
    public static let guestRoot = PostureChoice(
        word: "Root in VM", symbol: "person.badge.key", tone: .relaxed)
    /// A declared user shows its name, and `person.badge.key` when it has sudo.
    public static func guestDeclared(name: String, hasSudo: Bool) -> PostureChoice {
        PostureChoice(
            word: name, symbol: hasSudo ? "person.badge.key" : "person",
            tone: hasSudo ? .relaxed : .neutral)
    }

    public static let monitoringFull = PostureChoice(
        word: "Full coverage", symbol: "eye", tone: .neutral)
    public static func monitoringGaps(_ count: Int) -> PostureChoice {
        PostureChoice(
            word: "Gaps: \(count)", symbol: "eye.trianglebadge.exclamationmark",
            tone: .degraded)
    }
    public static func monitoringMetadataOnly(flows: Int) -> PostureChoice {
        PostureChoice(word: "Metadata only: \(flows) flows", symbol: "eye", tone: .neutral)
    }
}

/// Image status badges (4.3): same rule as posture.
public enum ImageStatus: String, Sendable, CaseIterable {
    case ready = "Ready"
    case building = "Building"
    case outdated = "Outdated"
    case buildFailed = "Build failed"
    case missing = "Missing"
    case inUse = "In use"

    public var tone: PostureTone {
        switch self {
        case .ready, .building, .inUse: .neutral
        case .outdated: .relaxed
        case .buildFailed, .missing: .degraded
        }
    }
    /// Building shows a progress ring; In use is shown as a count.
    public var showsProgressRing: Bool { self == .building }
    public var showsCount: Bool { self == .inUse }
}

/// Trust glyphs at the right edge of a timeline row (4.3).
public enum TrustGlyph: String, Sendable, CaseIterable {
    case hostObserved, guestReported, guestReportedWhileRoot, agentReported
    /// Amendment A3, ruling E8: a request the agent sent and the host saw. It is not a fact the
    /// host verified, so it has a glyph of its own.
    case agentSentHostSeen

    /// SF Symbol; nil for host-observed events, which show none.
    public var symbol: String? {
        switch self {
        case .hostObserved: nil
        case .guestReported, .guestReportedWhileRoot: "circle.dashed"
        case .agentReported: "person.wave.2"
        // Spec is silent: the symbol of the fourth glyph.
        case .agentSentHostSeen: "arrow.up.forward.circle"
        }
    }
    /// The glyph carries `exclamationmark` in the relaxed colour while the agent was root.
    public var hasExclamation: Bool { self == .guestReportedWhileRoot }
    public var spokenText: String? {
        switch self {
        case .hostObserved: nil
        case .guestReported: "Reported from inside the VM"
        case .guestReportedWhileRoot:
            "Reported from inside the VM while the agent had root: it may have been altered"
        case .agentReported: "Reported by the agent"
        case .agentSentHostSeen: "Sent by the agent, seen by the host"
        }
    }
}

/// Words on the timeline badges that are not the word of their colour type (spec 4.3, M5 plan
/// rulings E5 and E9). Run lifecycle and CHECKPOINT use the APPLY colours; DNS uses NET.
public enum BadgeWords {
    public static let run = "RUN"
    public static let dns = "DNS"
    public static let checkpoint = "CHECKPOINT"
}

extension Tokens {
    /// The timeline type with this badge word, for the colours of a badge.
    public static func timelineType(word: String) -> TimelineType? {
        timelineTypes.first { $0.word == word }
    }
}

// MARK: - Typography (4.4)

public enum TextWeight: String, Sendable { case regular, medium, semibold, bold }

public struct TextStyleToken: Sendable, Hashable {
    public let name: String
    /// "SF Pro" or "SF Mono".
    public let monospaced: Bool
    public let size: Double
    public let weight: TextWeight
    public let uppercase: Bool
    /// Tracking in points.
    public let tracking: Double
    public let tabularDigits: Bool
    public let usedFor: String
    /// SF Pro Rounded (design refresh plan, section 3.1): figures and page titles only.
    public var rounded: Bool = false
    /// The colour token the style is drawn in when it has one of its own; nil leaves the
    /// colour to the view.
    public var colorToken: String? = nil
}

// MARK: - The token table

public enum Tokens {
    // 4.2 Colour tokens.
    public static let baseColors: [ColorToken] = [
        ColorToken(
            name: "bgWindow", dark: "#14151F", light: "#FFFFFF",
            usedFor: "Content area behind lists and tabs"),
        ColorToken(
            name: "bgSidebar", dark: "#151720", light: "#F4F3F8",
            usedFor: "Sidebar, under the system sidebar material"),
        ColorToken(
            name: "bgCard", dark: "#1D202E", light: "#F5F4FA",
            usedFor: "Tab bar, swimlane card, metric tiles, inactive filter chips, posture strip"),
        ColorToken(
            name: "bgRaised", dark: "#212430", light: "#ECEBF3",
            usedFor: "Sidebar active-run card, icon buttons, hovered rows"),
        ColorToken(
            name: "bgPopover", dark: "#161D30", light: "#FFFFFF",
            usedFor: "Menu bar popover and notification-like panels"),
        ColorToken(
            name: "separator", dark: "#262837", light: "#E2E1EA",
            usedFor: "Dividers and hairlines"),
        ColorToken(
            name: "textPrimary", dark: "#F0F2F3", light: "#1B1C24",
            usedFor: "Titles and body text"),
        ColorToken(
            name: "textSecondary", dark: "#A8AEB4", light: "#5E6270",
            usedFor: "Timestamps, subtitles, values in tables"),
        ColorToken(
            name: "textTertiary", dark: "#8A8E99", light: "#686A73",
            usedFor: "Section headers such as ACTIVE (2) and RECENT"),
        ColorToken(
            name: "accent", dark: "#6335C4", light: "#5B2FC2",
            usedFor: "Primary buttons: New Run, Rebuild, Add Agent; toggles"),
        ColorToken(
            name: "accentSelected", dark: "#5A41AD", light: "#6A4FD0",
            usedFor: "Selected tab pill and selected filter chip"),
        ColorToken(
            name: "accentMuted", dark: "#3E2E74", light: "#E7E1FA",
            usedFor: "Selected sidebar item, selected popover row, selected settings pane"),
        ColorToken(
            name: "accentChart", dark: "#8E5BEB", light: "#6B3FD4",
            usedFor: "CPU and memory lines, memory bar; area fill at 25% opacity"),
        ColorToken(
            name: "relaxed", dark: "#E5C04A", light: "#866500",
            usedFor: "Posture segments the user relaxed; image Outdated"),
        ColorToken(
            name: "degraded", dark: "#F4675A", light: "#C2352A",
            usedFor: "Monitoring gaps, Build failed, configuration errors"),
    ]

    // 4.3 State colours. The specification gives one value, used in both appearances.
    public static let stateColors: [ColorToken] = [
        ColorToken(
            name: "statePaused", dark: "#E5C04A", light: "#E5C04A",
            usedFor: "Paused status square"),
        ColorToken(
            name: "stateCompleted", dark: "#9296A1", light: "#9296A1",
            usedFor: "Completed status square"),
        ColorToken(
            name: "stateFailed", dark: "#F4675A", light: "#F4675A",
            usedFor: "Failed status square"),
        ColorToken(
            name: "stateInterrupted", dark: "#E7862F", light: "#E7862F",
            usedFor: "Interrupted status square"),
        // Spec is silent: the specification says only "in green, as in the mockup" for the
        // Running symbol; the Claude Code green of the running pill text is used.
        ColorToken(
            name: "stateRunning", dark: "#5EC15C", light: "#5EC15C",
            usedFor: "Running checkmark.circle symbol"),
        ColorToken(
            name: "runningPillText", dark: "#5EC15C", light: "#5EC15C",
            usedFor: "Running pill text (Dashboard and Info)"),
        ColorToken(
            name: "runningPillBackground", dark: "#152C24", light: "#152C24",
            usedFor: "Running pill background (Dashboard and Info)"),
        ColorToken(
            name: "errorWord", dark: "#F96C5A", light: "#B64F42",
            usedFor: "Error words inside a row, such as error and INVALID_ARGS"),
    ]

    // 4.3 Agent colours.
    public static let builtInAgentColors: [ColorToken] = [
        ColorToken(
            name: "agentClaudeCode", dark: "#5EC15C", light: "#5EC15C", usedFor: "Claude Code"),
        ColorToken(name: "agentCodex", dark: "#5198FB", light: "#5198FB", usedFor: "Codex"),
        ColorToken(name: "agentDroid", dark: "#3FC1C9", light: "#3FC1C9", usedFor: "Droid"),
    ]

    /// A custom agent picks from these five (4.3); they are choices of the colour field
    /// (12.1), so they are listed as hex values and also given as assets.
    public static let customAgentPalette: [String] = [
        "#E5B03A", "#E06C9F", "#9AA0FF", "#7CC4FF", "#C3E88D",
    ]

    public static let customAgentColors: [ColorToken] = customAgentPalette.enumerated().map {
        ColorToken(
            name: "agentCustom\($0.offset + 1)", dark: $0.element, light: $0.element,
            usedFor: "Custom agent colour choice \($0.offset + 1)")
    }

    // 4.3 Timeline types, in the order of the specification.
    public static let timelineTypes: [TimelineType] = [
        TimelineType(
            word: "SYSTEM", stem: "System", badgeBackgroundDark: "#32343A",
            badgeTextDark: "#E8E9EE", laneColor: "#ABB0B9", lane: .input, symbol: "gearshape",
            fixedInBothAppearances: false),
        TimelineType(
            word: "USER", stem: "User", badgeBackgroundDark: "#253963",
            badgeTextDark: "#8AB4FF", laneColor: "#5294F4", lane: .input, symbol: "person.fill",
            fixedInBothAppearances: false),
        TimelineType(
            word: "CONTEXT", stem: "Context", badgeBackgroundDark: "#1D3424",
            badgeTextDark: "#7DED93", laneColor: "#5BB85F", lane: .input, symbol: "doc.text",
            fixedInBothAppearances: false),
        TimelineType(
            word: "ASSISTANT", stem: "Assistant", badgeBackgroundDark: "#322940",
            badgeTextDark: "#C9B5F2", laneColor: "#8F62C4", lane: .model, symbol: "sparkles",
            fixedInBothAppearances: false),
        TimelineType(
            word: "TOOL", stem: "Tool", badgeBackgroundDark: "#261F19",
            badgeTextDark: "#FFB13F", laneColor: "#E7862F", lane: .tools,
            symbol: "wrench.and.screwdriver", fixedInBothAppearances: false),
        TimelineType(
            word: "PROCESS", stem: "Process", badgeBackgroundDark: "#1E2A33",
            badgeTextDark: "#7FD3E8", laneColor: nil, lane: nil, symbol: "terminal",
            fixedInBothAppearances: false),
        TimelineType(
            word: "FILE", stem: "File", badgeBackgroundDark: "#2A2A1C",
            badgeTextDark: "#E5D07A", laneColor: nil, lane: nil, symbol: "doc.badge.plus",
            fixedInBothAppearances: false),
        TimelineType(
            word: "NET", stem: "Net", badgeBackgroundDark: "#1C2633",
            badgeTextDark: "#8FB8E8", laneColor: nil, lane: nil, symbol: "network",
            fixedInBothAppearances: false),
        TimelineType(
            word: "BLOCKED", stem: "Blocked", badgeBackgroundDark: "#3A1E1E",
            badgeTextDark: "#FF7A6B", laneColor: "#F14E4F", lane: .tools,
            symbol: "xmark.shield", fixedInBothAppearances: false),
        TimelineType(
            word: "APPLY", stem: "Apply", badgeBackgroundDark: "#3A1F31",
            badgeTextDark: "#F59AC9", laneColor: "#D86FA8", lane: .input,
            symbol: "arrow.down.doc", fixedInBothAppearances: false),
        // GAP: an amber band over all lanes. Spec is silent on the band colour; the badge
        // text colour (the amber of the relaxed token) is used.
        TimelineType(
            word: "GAP", stem: "Gap", badgeBackgroundDark: "#2E2A1A",
            badgeTextDark: "#E5C04A", laneColor: "#E5C04A", lane: nil, symbol: "eye.slash",
            fixedInBothAppearances: false),
        // ALERT: a red line over all lanes. Spec is silent on the light appearance; the
        // solid red badge with white text is kept in both.
        TimelineType(
            word: "ALERT", stem: "Alert", badgeBackgroundDark: "#CF4344",
            badgeTextDark: "#FFFFFF", laneColor: "#F14E4F", lane: nil,
            symbol: "exclamationmark.triangle.fill", fixedInBothAppearances: true),
    ]

    public static let timelineColors: [ColorToken] =
        timelineTypes.flatMap { type -> [ColorToken] in
            let light = type.badgeColorsLight
            var tokens = [
                ColorToken(
                    name: type.badgeBackgroundToken, dark: type.badgeBackgroundDark,
                    light: light.background, usedFor: "\(type.word) badge background"),
                ColorToken(
                    name: type.badgeTextToken, dark: type.badgeTextDark, light: light.text,
                    usedFor: "\(type.word) badge text"),
            ]
            if let lane = type.laneColor {
                tokens.append(
                    ColorToken(
                        name: type.laneToken, dark: lane, light: lane,
                        usedFor: "\(type.word) swimlane segment"))
            }
            return tokens
        } + [
            ColorToken(
                name: "laneToolFailed", dark: toolFailedLaneColor, light: toolFailedLaneColor,
                usedFor: "TOOL swimlane segment when the tool failed"),
            // Amendment C45: the lane of the `advisor` steps. Spec is silent on the colour; a
            // teal no other lane uses, 3:1 or more against `bgCard` in both appearances (WCAG
            // 1.4.11 for graphics).
            ColorToken(
                name: "laneAdvisor", dark: advisorLaneColorDark, light: advisorLaneColorLight,
                usedFor: "Advisor swimlane mark: a step of a suggestion"),
        ]

    /// The world map of the Network tab (amendment C40, ruling L12). WCAG 1.4.11 asks 3:1 for
    /// graphics: the 1 pt border reaches it against `bgCard` (3.46:1 dark, 3.35:1 light), the
    /// dot against the land (3.23:1 dark, 4.80:1 light), and the blocked dot (`relaxed`)
    /// against the land (5.83:1 dark, 3.26:1 light). The land fill is a calm area tone.
    public static let mapColors: [ColorToken] = [
        ColorToken(
            name: "mapLand", dark: "#3A4058", light: "#C9C7D6",
            usedFor: "Land fill of the Network tab's world map"),
        ColorToken(
            name: "mapBorder", dark: "#6A7394", light: "#86839A",
            usedFor: "Land border of the world map, 1 pt"),
        ColorToken(
            name: "mapDot", dark: "#A27BF0", light: "#5B2FC2",
            usedFor: "Destination dots on the world map"),
    ]

    /// The frame of the design refresh (plan section 3.1), with Preen's values
    /// (`PreenUI/Theme.swift`, `Palette`). Preen's "ink" is black on light and white on dark
    /// at a given opacity; the layered fills keep that opacity here.
    public static let frameColors: [ColorToken] = [
        ColorToken(
            name: "glow", dark: "#6335C4", light: "#5B2FC2",
            usedFor: "The soft glow of the window's ground and under an accent shape",
            darkAlpha: 0.30, lightAlpha: 0.07),
        // Preen's `glowFaint`: the second, fainter glow at the window's bottom right corner.
        ColorToken(
            name: "glowFaint", dark: "#8E5BEB", light: "#58E4EF",
            usedFor: "The faint glow at the bottom right of the window's ground",
            darkAlpha: 0.10, lightAlpha: 0.06),
        // Preen's `sidebarTint`: the sidebar lies over the window's ground and lets its glow
        // show through. Under Reduce Transparency the sidebar takes `bgSidebar` instead.
        ColorToken(
            name: "sidebarTint", dark: "#000000", light: "#F4F3F8",
            usedFor: "The translucent sidebar over the window's ground",
            darkAlpha: 0.28, lightAlpha: 0.55),
        // Preen's `dialogShadow`, softened for cards.
        ColorToken(
            name: "cardShadow", dark: "#000000", light: "#000000",
            usedFor: "The soft shadow under a card (`Tokens.Elevation.card`)",
            darkAlpha: 0.35, lightAlpha: 0.08),
        ColorToken(
            name: "edge", dark: "#FFFFFF", light: "#000000",
            usedFor: "The soft light along the top edge of a card, top of the gradient",
            darkAlpha: 0.12, lightAlpha: 0.06),
        ColorToken(
            name: "edgeFaint", dark: "#FFFFFF", light: "#000000",
            usedFor: "The bottom of the card's edge gradient",
            darkAlpha: 0.03, lightAlpha: 0.02),
        ColorToken(
            name: "rowHover", dark: "#FFFFFF", light: "#000000",
            usedFor: "A row of a card or list under the pointer",
            darkAlpha: 0.09, lightAlpha: 0.06),
        ColorToken(
            name: "selection", dark: "#FFFFFF", light: "#E7E1FA",
            usedFor: "The quiet fill of the chosen row of the sidebar",
            darkAlpha: 0.10, lightAlpha: 1),
        // Ruling G11: every field has a border. Preen has no field border of its own (its
        // hairline is 1.3:1); the border takes `mapBorder`'s values, which reach 3:1 against
        // the card (WCAG 1.4.11).
        ColorToken(
            name: "fieldBorder", dark: "#6A7394", light: "#86839A",
            usedFor: "The 1 pt border of every text field, picker and stepper"),
        // Ruling G11: every field has a focus ring. Preen's `focus`.
        ColorToken(
            name: "focusRing", dark: "#9EC7FF", light: "#2F6FD0",
            usedFor: "The ring around the field that has the keyboard focus"),
    ]

    /// Preen's category tints (`PreenUI/Theme.swift`, `Tint`), one value in both
    /// appearances. A tint means a category, never a status: a run state, a failure or a
    /// warning takes a state colour. Preen's `red` is left out because Preen uses it as the
    /// mark of a failure, which is a status.
    public static let categoryTintColors: [ColorToken] = CategoryTint.allCases.map {
        ColorToken(
            name: $0.tokenName, dark: $0.hex, light: $0.hex,
            usedFor: "Category tile and chart part (\($0.rawValue)); never a status")
    }

    /// The effort scale of ruling G11: green at the low end, blue at the normal step (2), red
    /// at the high end. Steps 0, 2, 3 and 4 take Preen's `good`, `info`, `warn` and `bad`;
    /// step 1 is a teal between green and blue (not in Preen). Each reaches 3:1 against the
    /// card in both appearances (ContrastTests).
    public static let effortColors: [ColorToken] = [
        ColorToken(
            name: "effortLevel0", dark: "#72E09E", light: "#2E8B4E",
            usedFor: "Effort bar, lowest step"),
        ColorToken(
            name: "effortLevel1", dark: "#4FD1C5", light: "#0E7C86",
            usedFor: "Effort bar, low step"),
        ColorToken(
            name: "effortLevel2", dark: "#80B3FF", light: "#2F6FD0",
            usedFor: "Effort bar, normal step"),
        ColorToken(
            name: "effortLevel3", dark: "#FFC75C", light: "#9A6A00",
            usedFor: "Effort bar, high step"),
        ColorToken(
            name: "effortLevel4", dark: "#F4675A", light: "#C2352A",
            usedFor: "Effort bar, highest step"),
    ]

    /// The effort step of `level`, clamped to 0...4.
    public static func effortLevel(_ level: Int) -> ColorToken {
        effortColors[min(max(level, 0), effortColors.count - 1)]
    }

    /// Every colour asset, in a stable order. `Colors.xcassets` is generated from this.
    public static var allColors: [ColorToken] {
        baseColors + stateColors + builtInAgentColors + customAgentColors + timelineColors
            + mapColors + frameColors + categoryTintColors + effortColors
    }

    // 4.4 Typography.
    public static let textStyles: [TextStyleToken] = [
        TextStyleToken(
            name: "title", monospaced: false, size: 17, weight: .semibold, uppercase: false,
            tracking: 0, tabularDigits: false,
            usedFor: "Run header title, page titles such as Runs and Virtual Machines"),
        TextStyleToken(
            name: "brand", monospaced: false, size: 17, weight: .semibold, uppercase: false,
            tracking: 0, tabularDigits: false,
            usedFor: "App name beside the icon at the top of the sidebar"),
        TextStyleToken(
            name: "body", monospaced: false, size: 13, weight: .regular, uppercase: false,
            tracking: 0, tabularDigits: false, usedFor: "Rows, settings, descriptions"),
        TextStyleToken(
            name: "bodyStrong", monospaced: false, size: 13, weight: .medium, uppercase: false,
            tracking: 0, tabularDigits: false,
            usedFor: "Run, project and agent names in lists"),
        TextStyleToken(
            name: "caption", monospaced: false, size: 11, weight: .regular, uppercase: false,
            tracking: 0, tabularDigits: false,
            usedFor: "Subtitles such as \"Running · 12m 34s\""),
        TextStyleToken(
            name: "section", monospaced: false, size: 11, weight: .semibold, uppercase: true,
            tracking: 0.6, tabularDigits: false, usedFor: "Sidebar section headers"),
        TextStyleToken(
            name: "badge", monospaced: false, size: 10, weight: .semibold, uppercase: true,
            tracking: 0.5, tabularDigits: false,
            usedFor: "Timeline type badges, status pills, origin badges"),
        // Design refresh plan, section 3.1: the metric becomes rounded bold (Preen's figures).
        TextStyleToken(
            name: "metric", monospaced: false, size: 22, weight: .bold, uppercase: false,
            tracking: 0, tabularDigits: true,
            usedFor: "Metric tiles: \"34%\", \"6.7 GB / 12 GB\"", rounded: true),
        // Design refresh plan, section 3.1: the page top, with Preen's title values.
        TextStyleToken(
            name: "pageTitle", monospaced: false, size: 26, weight: .semibold, uppercase: false,
            tracking: 0, tabularDigits: false,
            usedFor: "The title at the top of a page: Dashboard, Runs, Activity", rounded: true),
        TextStyleToken(
            name: "pageSubtitle", monospaced: false, size: 13, weight: .regular,
            uppercase: false, tracking: 0, tabularDigits: false,
            usedFor: "The line under a page title", colorToken: "textSecondary"),
        TextStyleToken(
            name: "mono", monospaced: true, size: 12, weight: .regular, uppercase: false,
            tracking: 0, tabularDigits: false,
            usedFor: "Timestamps, tool calls and arguments, logs, paths, IDs, YAML"),
    ]

    // 4.5 Layout and spacing.
    public enum Window {
        public static let initialWidth = 1280.0
        public static let initialHeight = 800.0
        public static let minimumWidth = 1024.0
        public static let minimumHeight = 680.0
    }

    public enum Sidebar {
        public static let width = 240.0
        public static let minimumWidth = 220.0
        public static let maximumWidth = 300.0
    }

    /// The session panel at the right of a run (task G-1 of the premium plan): one fixed width,
    /// whatever its values hold. A value that does not fit is cut with an ellipsis. It stays at
    /// 240 pt: wider, the run would lose its least width at the spec's least window (1024 pt)
    /// with the sidebar open. Nothing in it may be wider than the column
    /// (`RunSessionPanelFitRenderTests`).
    public enum Panel {
        /// The run list's width (`RunsLayout.sideColumnWidth`), so both side columns match
        /// (owner's test, 6 December 2026).
        public static let width = 260.0
        /// The widest a picker's label in the panel's top block may grow, chevron excluded: the
        /// card's inner width (260 less 2 x 16 of the panel and 2 x 16 of the card, so 196) less
        /// the key, the row's spacings and the picker's own chrome.
        public static let valueMaxWidth = 76.0
        /// The widest the Effort picker's label (the steps and the word) may grow, chevron
        /// excluded: the card's inner width less the picker's chrome, for the row that puts the
        /// picker under its key. The word is cut with an ellipsis past it.
        public static let effortMaxWidth = 132.0
        /// The width of the word in the session panel's menu boxes (Model, Effort, Context
        /// size), so the three boxes are one size; a longer word is cut in the middle.
        public static let menuWordWidth = 54.0
        /// The least width a run's Context and Settings tabs are laid out at (task G-3). In a
        /// narrower page they scroll sideways inside their own place, instead of cutting text.
        public static let leastTabWidth = 440.0
    }

    public enum Spacing {
        /// The steps: 4, 8, 12, 16, 24 pt.
        public static let steps: [Double] = [4, 8, 12, 16, 24]
        public static let xs = 4.0
        public static let s = 8.0
        public static let m = 12.0
        public static let l = 16.0
        public static let xl = 24.0
        /// Design refresh plan, section 3.1: 20 to 24 (Preen's `Gap.l`).
        public static let contentPadding = 24.0
        /// Design refresh plan, section 3.1: 12 to 16 (Preen's `Gap.m`).
        public static let cardGap = 16.0
    }

    /// The row heights of the content stay (design refresh plan, section 2).
    public enum RowHeight {
        public static let timeline = 30.0
        public static let runsList = 56.0
        public static let sidebarActiveRun = 44.0
        /// The sidebar row before the refresh; views still use it.
        public static let sidebarItem = 28.0
        /// One row of the refreshed sidebar (Preen's `Metrics.sidebarRow`).
        public static let sidebarRow = 32.0
        /// The side of the closed sidebar, a rail of tiles (ruling G2). Not in Preen.
        public static let sidebarRail = 48.0
        public static let tableRow = 28.0
        public static let postureStrip = 36.0
    }

    /// Corner radii. Values of the design refresh plan, section 3.1, from Preen's `Radius`.
    public enum Radius {
        /// Preen's `Radius.tile`.
        public static let card = 16.0
        /// A full capsule: larger than half of any control's height. SwiftUI clamps a
        /// rounded rectangle's radius to half its shorter side, so the ends turn round.
        public static let capsule = 999.0
        public static let pill = capsule
        public static let tabPill = capsule
        public static let iconButton = 8.0
        /// Preen's `Radius.small`: rows, fields and banners.
        public static let row = 10.0
        public static let field = 10.0
        public static let badge = 5.0
        public static let statusSquare = 3.0
    }

    /// The depth of a raised surface: one shadow for every card, in `cardShadow`'s colour.
    public struct Elevation: Sendable, Hashable {
        public let radius: Double
        public let y: Double

        /// Every page card and stat tile.
        public static let card = Elevation(radius: 12, y: 4)
    }

    /// The one ground of the main window (owner's review of 6 December 2026): the base colour
    /// with the glow from the top left corner, drawn once behind the sidebar and every page.
    public enum WindowGround {
        /// The glow from the top left corner fades out within this distance, so it runs under
        /// the sidebar and the top of the page alike.
        public static let glowRadius = 560.0
        /// The faint glow from the bottom right corner.
        public static let faintGlowRadius = 520.0
    }

    /// Durations of the frame's motion (design refresh plan, section 3.1). Under Reduce
    /// Motion there is no animation (`Animation.av`).
    public enum Motion {
        /// Hover and selection.
        public static let hover = 0.18
        /// A card or row that rises in.
        public static let riseIn = 0.3
    }

    /// Status square: 14 pt square, hollow stroke 1.5 pt (4.3, 4.6).
    public enum StatusSquareMetrics {
        public static let size = 14.0
        public static let hollowStroke = 1.5
    }

    // 4.7 Icons.
    public enum Icons {
        public static let sidebar: [(item: String, symbol: String)] = [
            ("Runs", "play.square"),
            ("History", "clock"),
            ("Projects", "folder.badge.gearshape"),
            ("Agents", "brain.head.profile"),
            ("Virtual Machines", "server.rack"),
            ("Settings", "gearshape"),
        ]
        public static let runTabs: [(item: String, symbol: String)] = [
            ("Timeline", "list.bullet"),
            ("Dashboard", "chart.bar.xaxis"),
            ("Files", "folder"),
            ("Network", "network"),
            ("Logs", "doc.plaintext"),
            ("Info", "info.circle"),
        ]
        public static let projectTabs: [(item: String, symbol: String)] = [
            ("Overview", "square.grid.2x2"),
            ("Image", "shippingbox"),
            ("Run settings", "slider.horizontal.3"),
            ("Network", "network"),
            ("YAML", "curlybraces"),
            ("Builds", "hammer"),
        ]
        public static let runHeader: [(item: String, symbol: String)] = [
            ("Open project", "arrow.up.forward.square"),
            ("Attach a terminal", "terminal"),
            ("More", "ellipsis"),
        ]
        public static let menuBarActions: [(item: String, symbol: String)] = [
            ("Open", "arrow.up.forward.app"),
            ("Refresh", "arrow.clockwise"),
            ("Settings", "gearshape"),
            ("Quit", "power"),
        ]
    }

    // MARK: Colour assets (Colors.xcassets)

    /// `Contents.json` of one colour set, with an Any and a Dark appearance. Components are
    /// written as 8-bit hex strings so no rounding enters. The output is deterministic.
    public static func colorsetJSON(for token: ColorToken) -> String {
        func components(_ c: HexColor, _ alpha: Double) -> String {
            func h(_ v: Int) -> String { String(format: "0x%02X", v) }
            return """
                      "color" : {
                        "color-space" : "srgb",
                        "components" : {
                          "alpha" : "\(String(format: "%.3f", alpha))",
                          "blue" : "\(h(c.blue))",
                          "green" : "\(h(c.green))",
                          "red" : "\(h(c.red))"
                        }
                      }
                """
        }
        return """
            {
              "colors" : [
                {
            \(components(token.lightColor, token.lightAlpha)),
                  "idiom" : "universal"
                },
                {
                  "appearances" : [
                    {
                      "appearance" : "luminosity",
                      "value" : "dark"
                    }
                  ],
            \(components(token.darkColor, token.darkAlpha)),
                  "idiom" : "universal"
                }
              ],
              "info" : {
                "author" : "xcode",
                "version" : 1
              }
            }

            """
    }

    /// `Contents.json` of the catalogue itself.
    public static let catalogJSON = """
        {
          "info" : {
            "author" : "xcode",
            "version" : 1
          }
        }

        """
}
