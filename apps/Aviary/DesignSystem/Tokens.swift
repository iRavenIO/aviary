import Foundation

// The design tokens: every colour, size, space, radius, font style and duration of the app.
// The values are those of the iRaven design. This file holds data only and imports no UI framework,
// so the token generator and the tests can read it. Every colour is a named asset with an Any and
// a Dark appearance; view code never writes a raw value (scripts/check-design-values.py) and reads
// colours through `Color.av` (Color+Aviary.swift).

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
}

// MARK: - Colour tokens

/// One named colour asset: a hex value for the Dark and the Any (light) appearance.
public struct ColorToken: Sendable, Hashable {
    public let name: String
    public let dark: String
    public let light: String
    public let usedFor: String
    /// Opacity of the Dark value, 0 to 1. Solid (1) unless the token is a layered fill.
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

/// The six kinds of the design. They say what kind
/// of thing something is, such as an event or a file, and never a state. Each is a quiet ground
/// with a word or an icon in its own colour on it. Where a word already says it, there is none.
public enum CategoryKind: String, Sendable, CaseIterable {
    case sea, violet, green, sand, rose, slate

    private typealias Pair = (dark: String, light: String)

    private var values: (ground: Pair, word: Pair) {
        switch self {
        case .sea: (("#1B3344", "#DCE9F2"), ("#A3C9E4", "#26587A"))
        case .violet: (("#2E2644", "#E8E1F3"), ("#C5B2E8", "#5E4390"))
        case .green: (("#1A372D", "#DDEDE5"), ("#9AD2B8", "#24644C"))
        case .sand: (("#382F1D", "#F1E8D6"), ("#DCC38E", "#6E5219"))
        case .rose: (("#3D252F", "#F4E1E7"), ("#E3AEC0", "#87405C"))
        case .slate: (("#293237", "#E4E8EA"), ("#B4C1C7", "#47565D"))
        }
    }

    private var stem: String { "kind" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    /// The asset names, such as `kindSeaGround` and `kindSeaWord`.
    public var groundToken: String { stem + "Ground" }
    public var wordToken: String { stem + "Word" }

    var tokens: [ColorToken] {
        [
            ColorToken(
                name: groundToken, dark: values.ground.dark, light: values.ground.light,
                usedFor: "The ground of the kind \(rawValue)"),
            ColorToken(
                name: wordToken, dark: values.word.dark, light: values.word.light,
                usedFor: "A word, an icon or a mark of the kind \(rawValue)"),
        ]
    }
}

/// The parts of a chart, a map or a meter, strongest first. The second
/// and the third are too soft to stand alone: a name or a number stands beside them. What comes
/// after three parts is one group, `rest`.
public enum DataPart: Int, Sendable, CaseIterable {
    case first = 1
    case second, third, rest

    public var token: String { "data\(rawValue)" }

    /// The part of the item at `index` when the largest stand first.
    public static func at(_ index: Int) -> DataPart {
        DataPart(rawValue: min(max(index, 0), 3) + 1) ?? .rest
    }
}

// MARK: - Timeline types

/// A swimlane.
public enum TimelineLane: String, Sendable, CaseIterable {
    case input = "Input"
    case model = "Model"
    case tools = "Tools"
}

/// What the colour of an event type says: which of the six kinds it is, or a state.
public enum TimelineTone: Sendable, Hashable {
    case kind(CategoryKind)
    /// A colour token of a state: `relaxed` or `degraded`. The badge then has an icon too.
    case state(String)
}

/// A timeline event type: an upper case badge word, its colour and an SF Symbol.
public struct TimelineType: Sendable, Hashable {
    /// Upper case badge word.
    public let word: String
    public let tone: TimelineTone
    /// Lane, or nil for the types that are nested or span all lanes.
    public let lane: TimelineLane?
    public let symbol: String

    public init(word: String, tone: TimelineTone, lane: TimelineLane?, symbol: String) {
        self.word = word
        self.tone = tone
        self.lane = lane
        self.symbol = symbol
    }

    /// BLOCKED and ALERT.
    public var isAlarm: Bool { tone == .state("degraded") }

    /// The token of the type's mark on a lane, and of the word or the icon on its badge.
    public var markToken: String {
        switch tone {
        case .kind(let kind): kind.wordToken
        case .state(let token): token
        }
    }
}

// MARK: - Run states

public enum RunState: String, Sendable, CaseIterable {
    case queued, starting, running, paused, completed, failed, interrupted

    /// The word beside the state's icon.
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

    /// The icon of the state, the same in a badge, a row and a table.
    /// Each has a shape of its own. Running goes on, so it has no check: that is the sign of
    /// Completed.
    public var symbol: String {
        switch self {
        case .queued: Tokens.Icons.State.waiting.symbol
        case .starting: Tokens.Icons.State.starting.symbol
        case .running: Tokens.Icons.State.running.symbol
        case .paused: Tokens.Icons.State.paused.symbol
        case .completed: Tokens.Icons.State.done.symbol
        case .failed: Tokens.Icons.State.failed.symbol
        case .interrupted: Tokens.Icons.State.stopped.symbol
        }
    }

    /// Colour token of the state's icon. A run that waits is as quiet as one that is over, and one
    /// that starts has the colour of a running one.
    public var token: String {
        switch self {
        case .starting, .running: "stateRunning"
        case .paused: "statePaused"
        case .queued, .completed: "stateCompleted"
        case .failed: "stateFailed"
        case .interrupted: "stateInterrupted"
        }
    }
}

/// The reasons beside Queued.
public enum QueueReason: String, Sendable, CaseIterable {
    case memory = "memory"
    case macOSSlot = "macOS slot"
    case imageBuild = "image build"
}

// MARK: - Change status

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

    /// The pending chip stands out: it is drawn in the `link` colour.
    public var isHighlighted: Bool { self == .pending }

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

// MARK: - Posture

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
        word: "Open, monitored", symbol: Tokens.Icons.Thing.network.symbol, tone: .relaxed)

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

/// Image status badges: same rule as posture.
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

/// Trust glyphs at the right edge of a timeline row.
public enum TrustGlyph: String, Sendable, CaseIterable {
    case hostObserved, guestReported, guestReportedWhileRoot, agentReported
    /// A request the agent sent and the host saw. It is not a fact the
    /// host verified, so it has a glyph of its own.
    case agentSentHostSeen

    /// SF Symbol; nil for host-observed events, which show none.
    public var symbol: String? {
        switch self {
        case .hostObserved: nil
        case .guestReported: "circle.dashed"
        case .guestReportedWhileRoot: "exclamationmark.circle"
        case .agentReported: "person.wave.2"
        // The symbol of the fourth glyph.
        case .agentSentHostSeen: "arrow.up.forward.circle"
        }
    }
    /// The glyph has an exclamation mark while the agent was root.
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

/// Words on the timeline badges that are not the word of their colour type. Run lifecycle and CHECKPOINT use the APPLY colours; DNS uses NET.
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

// MARK: - Typography

public enum TextWeight: String, Sendable { case regular, medium, semibold, bold }

public struct TextStyleToken: Sendable, Hashable {
    public let name: String
    /// "SF Pro" or "SF Mono".
    public let monospaced: Bool
    public let size: Double
    public let weight: TextWeight
    public let tabularDigits: Bool
    public let usedFor: String
    /// Schibsted Grotesk, the font of titles, the product's name and large numbers
    /// (`DisplayFont`). Every other style is the font of the system.
    public var display: Bool = false
    /// The colour token the style is drawn in when it has one of its own; nil leaves the
    /// colour to the view.
    public var colorToken: String? = nil
}

// MARK: - The token table

public enum Tokens {
    /// The surfaces, the text and the accent: steps of one family. In dark the sidebar is the
    /// darkest and each step up is lighter; in light the ground is tinted and a card is white.
    public static let baseColors: [ColorToken] = [
        ColorToken(
            name: "bgWindow", dark: "#0E1C24", light: "#F3F6F8",
            usedFor: "The flat ground of the window and of every page"),
        ColorToken(
            name: "bgSidebar", dark: "#0A161D", light: "#E6EDF1",
            usedFor: "The ground of the sidebar and of the rail"),
        ColorToken(
            name: "bgCard", dark: "#152731", light: "#FFFFFF",
            usedFor: "Cards, tables, panels"),
        ColorToken(
            name: "bgRaised", dark: "#1D3440", light: "#FFFFFF",
            usedFor: "What stands on a card: a count, a thumb"),
        ColorToken(
            name: "bgPopover", dark: "#1D3440", light: "#FFFFFF",
            usedFor: "Dialogs, menus, popovers and toasts"),
        ColorToken(
            name: "chosen", dark: "#1C3441", light: "#D3E0E6",
            usedFor: "The chosen place, tab, segment, filter and row, with textPrimary in semibold"),
        ColorToken(
            name: "separator", dark: "#253B47", light: "#D9E2E7",
            usedFor: "Dividers, the line around a card, the land of the map"),
        ColorToken(
            name: "textPrimary", dark: "#ECF3F6", light: "#0C2029",
            usedFor: "Titles and body text"),
        ColorToken(
            name: "textSecondary", dark: "#A8BDC6", light: "#435A64",
            usedFor: "Timestamps, subtitles, heads of tables; quiet words on a chosen row"),
        ColorToken(
            name: "textTertiary", dark: "#8FA6B0", light: "#546A74",
            usedFor: "Section names, notes, line icons; never on a chosen or hovered row"),
        ColorToken(
            name: "accent", dark: "#F5885D", light: "#FF8A5C",
            usedFor: "The one main action of a view; never text, never a thin line"),
        ColorToken(
            name: "accentHover", dark: "#F79B76", light: "#F47A4A",
            usedFor: "The main action under the pointer"),
        ColorToken(
            name: "accentPressed", dark: "#E2764B", light: "#EC6F3F",
            usedFor: "The main action while it is pressed"),
        ColorToken(
            name: "onAccent", dark: "#0C2029", light: "#0C2029",
            usedFor: "Text and icons on the accent"),
        ColorToken(
            name: "mark", dark: "#F5885D", light: "#C4481A",
            usedFor: "Ticks, radios, switches, sliders, progress; the icon of the chosen place"),
        ColorToken(
            name: "link", dark: "#8CC8E0", light: "#17617C",
            usedFor: "Links and other text that takes a click"),
        ColorToken(
            name: "relaxed", dark: "#E3C063", light: "#7A5A00",
            usedFor: "The state warn: what the user relaxed, image Outdated, a gap"),
        ColorToken(
            name: "degraded", dark: "#F48FA1", light: "#B0204A",
            usedFor: "The state bad: Build failed, what was refused, configuration errors"),
    ]

    public static let surfaceColors: [ColorToken] = [
        ColorToken(
            name: "info", dark: "#8CC8E0", light: "#17617C",
            usedFor: "The state info: a fact to know, with an icon and a word"),
        ColorToken(
            name: "field", dark: "#0C1920", light: "#FFFFFF",
            usedFor: "The ground of a text field, under fieldBorder"),
        ColorToken(
            name: "well", dark: "#000000", light: "#F3F6F8",
            usedFor: "The ground of code and logs inside a card",
            darkAlpha: 0.24),
        ColorToken(
            name: "quiet", dark: "#FFFFFF", light: "#0C2029",
            usedFor: "A plain button",
            darkAlpha: 0.04, lightAlpha: 0.04),
        ColorToken(
            name: "quietHover", dark: "#FFFFFF", light: "#0C2029",
            usedFor: "A plain button under the pointer",
            darkAlpha: 0.07, lightAlpha: 0.08),
        ColorToken(
            name: "scrim", dark: "#040C10", light: "#0C2029",
            usedFor: "The ground behind a dialog",
            darkAlpha: 0.6, lightAlpha: 0.4),
    ]

    /// The states of a run: good, warn, bad, or quiet when it is over. A state is always an icon
    /// and a word too, and its ground is 10 percent of its colour.
    public static let stateColors: [ColorToken] = [
        ColorToken(
            name: "statePaused", dark: "#E3C063", light: "#7A5A00", usedFor: "Paused"),
        ColorToken(
            name: "stateCompleted", dark: "#8FA6B0", light: "#546A74",
            usedFor: "Completed, and Queued"),
        ColorToken(
            name: "stateFailed", dark: "#F48FA1", light: "#B0204A", usedFor: "Failed"),
        ColorToken(
            name: "stateInterrupted", dark: "#E3C063", light: "#7A5A00", usedFor: "Interrupted"),
        ColorToken(
            name: "stateRunning", dark: "#7CCFA0", light: "#1B7345",
            usedFor: "Running, Starting, and what went well"),
        ColorToken(
            name: "errorWord", dark: "#F48FA1", light: "#B0204A",
            usedFor: "Error words inside a row, such as error and INVALID_ARGS"),
    ]

    /// The parts of charts, meters and the map (`DataPart`).
    public static let dataColors: [ColorToken] = [
        ColorToken(
            name: "data1", dark: "#6BB3CC", light: "#1F6F8B",
            usedFor: "The strongest part of a chart; a usage bar; a place on the map"),
        ColorToken(
            name: "data2", dark: "#438AA4", light: "#5E9DB3",
            usedFor: "The second part of a chart, with a name or a number beside it"),
        ColorToken(
            name: "data3", dark: "#2F6377", light: "#A3C6D3",
            usedFor: "The third part of a chart, with a name or a number beside it"),
        ColorToken(
            name: "data4", dark: "#7F97A2", light: "#7A8F98",
            usedFor: "The rest of a chart as one group"),
    ]

    /// The six kinds (`CategoryKind`).
    public static let kindColors: [ColorToken] = CategoryKind.allCases.flatMap(\.tokens)

    /// The timeline types, in their fixed order. Their kinds are: input sea, model violet, tools sand, files green, the network and the
    /// system slate.
    public static let timelineTypes: [TimelineType] = [
        TimelineType(word: "SYSTEM", tone: .kind(.slate), lane: .input, symbol: "gearshape"),
        TimelineType(word: "USER", tone: .kind(.sea), lane: .input, symbol: "person.fill"),
        TimelineType(word: "CONTEXT", tone: .kind(.sea), lane: .input, symbol: "doc.text"),
        TimelineType(word: "ASSISTANT", tone: .kind(.violet), lane: .model, symbol: "sparkles"),
        TimelineType(
            word: "TOOL", tone: .kind(.sand), lane: .tools, symbol: "wrench.and.screwdriver"),
        TimelineType(word: "PROCESS", tone: .kind(.sand), lane: nil, symbol: "terminal"),
        TimelineType(word: "FILE", tone: .kind(.green), lane: nil, symbol: "doc.badge.plus"),
        TimelineType(
            word: "NET", tone: .kind(.slate), lane: nil, symbol: Icons.Thing.network.symbol),
        TimelineType(
            word: "BLOCKED", tone: .state("degraded"), lane: .tools, symbol: "xmark.shield"),
        TimelineType(word: "APPLY", tone: .kind(.green), lane: .input, symbol: "arrow.down.doc"),
        TimelineType(word: "GAP", tone: .state("relaxed"), lane: nil, symbol: "eye.slash"),
        TimelineType(
            word: "ALERT", tone: .state("degraded"), lane: nil,
            symbol: Icons.State.warning.symbol),
        TimelineType(word: "ADVISOR", tone: .kind(.rose), lane: .input, symbol: "lightbulb"),
        TimelineType(
            word: "BROWSER", tone: .kind(.slate), lane: .input, symbol: Icons.Thing.browser.symbol),
    ]

    /// The ground is flat: no glow, no light edge, no shadow under a card.
    public static let frameColors: [ColorToken] = [
        ColorToken(
            name: "rowHover", dark: "#FFFFFF", light: "#0C2029",
            usedFor: "A row of a card or list under the pointer",
            darkAlpha: 0.07, lightAlpha: 0.08),
        ColorToken(
            name: "fieldBorder", dark: "#6F8D9A", light: "#72868F",
            usedFor: "The border of every text field, picker and stepper; a switch that is off"),
        ColorToken(
            name: "focusRing", dark: "#8CC8E0", light: "#17617C",
            usedFor: "The ring around the control that has the keyboard focus"),
    ]

    /// Every colour asset, in a stable order. `Colors.xcassets` is generated from this.
    public static var allColors: [ColorToken] {
        baseColors + surfaceColors + stateColors + dataColors + kindColors + frameColors
    }

    /// The styles of text. Nothing is smaller than 12 pt. No style writes in capital letters or
    /// spaces its letters: a badge word is upper case only where the log's is.
    public static let textStyles: [TextStyleToken] = [
        TextStyleToken(
            name: "pageTitle", monospaced: false, size: 27, weight: .bold,
            tabularDigits: false,
            usedFor: "The title at the top of a page: Dashboard, Runs, Activity", display: true),
        TextStyleToken(
            name: "dialogTitle", monospaced: false, size: 20, weight: .bold,
            tabularDigits: false,
            usedFor: "The title of a dialog, a sheet, a detail window or an empty page",
            display: true),
        TextStyleToken(
            name: "brand", monospaced: false, size: 20, weight: .bold,
            tabularDigits: false,
            usedFor: "The product's name beside the raven at the top of the sidebar", display: true),
        TextStyleToken(
            name: "metric", monospaced: false, size: 24, weight: .bold,
            tabularDigits: true,
            usedFor: "Large numbers: \"34%\", \"6.7 GB / 12 GB\"", display: true),
        TextStyleToken(
            name: "cardTitle", monospaced: false, size: 15, weight: .semibold,
            tabularDigits: false, usedFor: "The title of a card and of a group in a panel"),
        TextStyleToken(
            name: "pageSubtitle", monospaced: false, size: 13, weight: .regular,
            tabularDigits: false,
            usedFor: "The line under a page title", colorToken: "textSecondary"),
        TextStyleToken(
            name: "body", monospaced: false, size: 13, weight: .regular,
            tabularDigits: false,
            usedFor: "Rows, settings, descriptions"),
        TextStyleToken(
            name: "bodyStrong", monospaced: false, size: 13, weight: .semibold,
            tabularDigits: false,
            usedFor: "Run, project and agent names in lists, buttons"),
        TextStyleToken(
            name: "caption", monospaced: false, size: 12, weight: .regular,
            tabularDigits: false,
            usedFor: "Subtitles such as \"Running · 12m 34s\""),
        TextStyleToken(
            name: "section", monospaced: false, size: 12, weight: .semibold,
            tabularDigits: false,
            usedFor: "Section names in the sidebar, heads of tables, turns of a log"),
        TextStyleToken(
            name: "badge", monospaced: false, size: 12, weight: .semibold,
            tabularDigits: false,
            usedFor: "Timeline type badges, status pills, origin badges"),
        TextStyleToken(
            name: "mono", monospaced: true, size: 12, weight: .regular,
            tabularDigits: false,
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
        public static let width = 220.0
        public static let minimumWidth = 220.0
        public static let maximumWidth = 300.0
    }

    /// The session panel at the right of a run: one fixed width,
    /// whatever its values hold. A value that does not fit is cut with an ellipsis. It stays at
    /// 240 pt: wider, the run would lose its least width at the least window width (1024 pt)
    /// with the sidebar open. Nothing in it may be wider than the column
    /// (`RunSessionPanelFitRenderTests`).
    public enum Panel {
        /// The run list's width (`RunsLayout.sideColumnWidth`), so both side columns match.
        public static let width = 260.0
        /// The widest a picker's label in the settings of a run may grow, chevron excluded. "Ask
        /// each time" fits whole; a longer title is cut.
        public static let valueMaxWidth = 96.0
        /// The widest the Effort picker's label (the steps and the word) may grow, chevron
        /// excluded: the card's inner width less the picker's chrome, for the row that puts the
        /// picker under its key. The word is cut with an ellipsis past it.
        public static let effortMaxWidth = 132.0
        /// The least width a run's Context and Settings tabs are laid out at. In a
        /// narrower page they scroll sideways inside their own place, instead of cutting text.
        public static let leastTabWidth = 440.0
    }

    /// The control of a window.
    public enum Control {
        /// The height of a button, a field and a picker.
        public static let height = 32.0
        /// The height of every badge.
        public static let badge = 22.0
    }

    /// The longest line of body text.
    public enum Reading {
        public static let width = 560.0
    }

    public enum Spacing {
        /// The steps of the spacing scale.
        public static let steps: [Double] = [xs, s, m, l, xl, xxl, xxxl, huge]
        public static let xs = 4.0
        public static let s = 8.0
        public static let m = 12.0
        public static let l = 16.0
        public static let xl = 24.0
        public static let xxl = 32.0
        public static let xxxl = 48.0
        public static let huge = 64.0
        /// Around the content of a page.
        public static let contentPadding = xl
        /// Between two cards, and between the head of a page and what follows it.
        public static let cardGap = xl
    }

    /// The heights of rows.
    public enum RowHeight {
        public static let timeline = 30.0
        public static let runsList = 56.0
        public static let sidebarActiveRun = 44.0
        /// A small row.
        public static let sidebarItem = 28.0
        /// One row of the sidebar.
        public static let sidebarRow = 32.0
        /// The side of the closed sidebar, a rail of icons.
        public static let sidebarRail = 72.0
        public static let tableRow = 28.0
        /// A row of a list, and one with a second line.
        public static let row = 40.0
        public static let rowTwo = 52.0
    }

    /// The shadow of what floats, and of nothing else: a menu, a popover, a toast. It is half as
    /// strong as the shadow of a web menu. The system gives a window and a sheet theirs.
    public enum FloatShadow {
        public static let color = HexColor("#040C10")
        public static let opacity = 0.16
        public static let radius = 20.0
        public static let y = 14.0
    }

    /// Corner radii. Buttons, chips, tabs and the chosen place in the
    /// sidebar are fully round.
    public enum Radius {
        /// The bars that stand for text while something loads.
        public static let bone = 6.0
        /// Rows, fields and banners.
        public static let row = 10.0
        public static let field = row
        public static let card = 16.0
        /// Dialogs, sheets and floating panels.
        public static let dialog = 20.0
        /// Fully round: larger than half of any control's height. SwiftUI clamps a rounded
        /// rectangle's radius to half its shorter side, so the ends turn round.
        public static let capsule = 999.0
        public static let pill = capsule
        public static let tabPill = capsule
        public static let iconButton = capsule
        /// A bar on a lane of the timeline, a mark and not a surface.
        public static let laneMark = 3.0
    }

    /// The sizes of an SF Symbol that stands alone; one beside a text takes the text's size.
    public enum SymbolSize {
        /// Chevrons, the glyphs of a lane, marks in a chip.
        public static let small = 10.0
        /// Tabs and chips.
        public static let regular = 12.0
        /// Icon buttons.
        public static let large = 14.0
        /// The box every line icon of a place, a number and a state is fitted into (`LineIcon`).
        public static let place = 16.0
        /// The symbol of an empty tab.
        public static let empty = 32.0
    }

    /// Durations in seconds. Movement starts fast and ends slowly. Under
    /// Reduce Motion there is none (`Animation.av`).
    public enum Motion {
        /// The pointer: hover, press and selection.
        public static let hover = 0.12
        /// What opens: a group, a popover, a toast.
        public static let open = 0.2
        /// What moves from one place to another.
        public static let move = 0.3
    }

    // 4.7 Icons.
    public enum Icons {
        /// One icon for one thing. The sidebar, the tabs, the lanes, the events and the empty pages
        /// take it from here, so a thing looks the same everywhere and no two look alike.
        public enum Thing: String, Sendable, CaseIterable {
            case dashboard, runs, review, activity, network, context, memory, images, settings
            case terminal, changes, timeline, browser, containers, runSettings

            public var symbol: String {
                switch self {
                case .dashboard: "square.grid.2x2"
                case .runs: "play.square"
                case .review: "checkmark.circle"
                case .activity: "waveform.path.ecg"
                case .network: "network"
                case .context: "gauge.with.dots.needle.33percent"
                case .memory: "brain"
                case .images: "shippingbox"
                case .settings: "gearshape"
                case .terminal: "terminal"
                case .changes: "plusminus"
                case .timeline: "clock"
                case .browser: "macwindow"
                case .containers: "rectangle.stack"
                case .runSettings: "slider.horizontal.3"
                }
            }
        }

        /// One icon for each state, outlined as every icon. A run, a
        /// container, a background task, an event and a result line take it from here.
        public enum State: String, Sendable, CaseIterable {
            case waiting, starting, running, paused, done, failed, stopped, refused, warning, info

            public var symbol: String {
                switch self {
                case .waiting: "hourglass.circle"
                case .starting: "circle.dotted"
                case .running: "play.circle"
                case .paused: "pause.circle"
                case .done: "checkmark.circle"
                case .failed: "xmark.circle"
                case .stopped: "stop.circle"
                case .refused: "nosign"
                case .warning: "exclamationmark.triangle"
                case .info: "info.circle"
                }
            }
        }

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
