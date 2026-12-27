import Testing

@testable import AviaryDesignSystem

/// Text has a contrast of at least 4.5 to 1 with every ground it stands on, and a shape that
/// carries meaning at least 3 to 1, in both appearances. Two pairs are left out because the parts never draw them: `textTertiary` on what is
/// chosen, under the pointer or pressed (quiet words are `textSecondary` there), and the colour of
/// a state as a word on `chosen` (its word is `textPrimary`, its icon has the colour).
@Suite struct ContrastTests {
    /// A colour and the layers it lies on: the ground first, then each fill over it.
    struct Pair {
        let colour: String
        let layers: [Layer]
        let least: Double

        init(_ colour: String, on layers: [Layer], least: Double) {
            self.colour = colour
            self.layers = layers
            self.least = least
        }

        func id(_ appearance: String) -> String {
            "\(appearance): \(colour) on "
                + layers.reversed().map(\.name).joined(separator: " over ")
        }
    }

    struct Layer: ExpressibleByStringLiteral {
        let token: String
        /// An opacity the view gives the colour itself; nil for the token's own.
        var opacity: Double?
        var name: String { opacity.map { "\(token) at \(Int($0 * 100))%" } ?? token }

        init(_ token: String, opacity: Double? = nil) {
            self.token = token
            self.opacity = opacity
        }
        init(stringLiteral value: String) { self.init(value) }
    }

    private static let surfaces = ["bgWindow", "bgSidebar", "bgCard", "bgRaised", "bgPopover"]

    /// The colours a state pill has for its sign and its ground.
    private static let pillTones = [
        "relaxed", "degraded", "info", "textSecondary", "statePaused", "stateRunning",
        "stateCompleted", "stateFailed", "stateInterrupted",
    ]

    private func token(_ name: String) -> ColorToken? {
        Tokens.allColors.first { $0.name == name }
    }

    private func ground(_ layers: [Layer], _ appearance: String) -> HexColor? {
        var result: HexColor?
        for layer in layers {
            guard let t = token(layer.token) else { return nil }
            let dark = appearance == "dark"
            let colour = dark ? t.darkColor : t.lightColor
            let opacity = layer.opacity ?? (dark ? t.darkAlpha : t.lightAlpha)
            result = result.map { colour.over($0, opacity: opacity) } ?? colour
        }
        return result
    }

    private func ratio(_ pair: Pair, _ appearance: String) -> Double? {
        guard let fg = token(pair.colour), let bg = ground(pair.layers, appearance) else {
            return nil
        }
        return HexColor.contrast(appearance == "dark" ? fg.darkColor : fg.lightColor, bg)
    }

    // MARK: The pairs

    private var textPairs: [Pair] {
        func text(_ colours: [String], _ grounds: [[Layer]]) -> [Pair] {
            colours.flatMap { c in grounds.map { Pair(c, on: $0, least: 4.5) } }
        }
        let plain = Self.surfaces.map { [Layer($0)] }
        // Text on the surfaces, on a row under the pointer or chosen, on a plain button, in a
        // field and in a code well.
        var pairs = text(["textPrimary", "textSecondary", "textTertiary", "link"], plain)
        pairs += text(
            ["textPrimary", "textSecondary", "link"],
            [["chosen"]]
                + ["bgWindow", "bgSidebar", "bgCard", "bgRaised"].flatMap { ground -> [[Layer]] in
                    [[Layer(ground), "rowHover"], [Layer(ground), "quietHover"]]
                })
        pairs += text(
            ["textPrimary", "textSecondary", "textTertiary", "link"],
            [
                ["bgWindow", "quiet"], ["bgCard", "quiet"], ["bgRaised", "quiet"], ["field"],
                ["bgCard", "well"], ["bgWindow", "well"],
            ])
        // Words in the colour of a state, alone.
        pairs += text(
            [
                "relaxed", "degraded", "errorWord", "info", "stateRunning", "stateCompleted",
                "stateFailed", "stateInterrupted",
            ],
            [["bgWindow"], ["bgCard"]])
        // The same on a ground of their own: the container states and the lines of a diff.
        for word in ["stateRunning", "stateCompleted", "stateFailed"] {
            let ground = Layer(word, opacity: ComponentMetrics.stateGround)
            pairs += text([word], [["bgWindow", ground], ["bgCard", ground]])
        }
        // The word of a pill has the text's colour, on the ground of every state.
        for tone in Self.pillTones {
            let ground = Layer(tone, opacity: ComponentMetrics.stateGround)
            pairs += text(
                ["textPrimary"], [["bgWindow", ground], ["bgCard", ground], ["chosen", ground]])
        }
        // What stands on the accent and on the ground of a kind.
        pairs += text(["onAccent"], [["accent"], ["accentHover"], ["accentPressed"]])
        for kind in CategoryKind.allCases {
            pairs += text([kind.wordToken], [[Layer(kind.groundToken)], ["bgCard"], ["bgWindow"]])
        }
        return pairs
    }

    private var shapePairs: [Pair] {
        func shape(_ names: [String], _ grounds: [[Layer]]) -> [Pair] {
            names.flatMap { n in grounds.map { Pair(n, on: $0, least: 3) } }
        }
        let plain = Self.surfaces.map { [Layer($0)] }
        var pairs = shape(["mark", "fieldBorder", "focusRing"], plain)
        // The icon of the chosen place, a tick on what is chosen or under the pointer.
        pairs += shape(
            ["mark", "textTertiary"],
            [
                ["chosen"], ["bgWindow", "quietHover"], ["bgCard", "quietHover"],
                ["bgSidebar", "quietHover"],
            ])
        // The sign of a state pill on its own ground, also in a chosen row.
        for tone in Self.pillTones {
            let ground = Layer(tone, opacity: ComponentMetrics.stateGround)
            pairs += shape(
                [tone], [["bgWindow", ground], ["bgCard", ground], ["chosen", ground]])
        }
        // The knob of a switch on its track; off its edge and its knob are one grey.
        pairs += shape(["bgCard"], [["mark"]])
        pairs += shape(["fieldBorder"], [["field"]])
        // The bars of the lanes on their track.
        pairs += shape([DataPart.first.token, "degraded"], [["bgCard", "quiet"]])
        // States on the card and the window. `data2` and `data3` may be lighter than 3 to 1: every
        // part of a chart has its name and number beside it.
        pairs += shape(
            [DataPart.first.token, DataPart.rest.token]
                + Tokens.stateColors.map(\.name).filter { $0.hasPrefix("state") },
            [["bgWindow"], ["bgCard"]])
        // The map: a place on the land.
        pairs += shape([DataPart.first.token, "degraded"], [["separator"]])
        return pairs
    }

    /// Pairs that fall short, with their contrast. There is none, and none may be added without
    /// its reason. The test fails when a pair outside this list falls short, when a number is not
    /// the one written here, and when a listed pair no longer falls short.
    static let knownExceptions: [String: Double] = [:]

    @Test func everyPairReachesItsContrast() {
        var short: [String: Double] = [:]
        for pair in textPairs + shapePairs {
            for appearance in ["dark", "light"] {
                guard let value = ratio(pair, appearance) else {
                    Issue.record("unknown token in \(pair.id(appearance))")
                    continue
                }
                if value < pair.least { short[pair.id(appearance)] = value }
            }
        }
        for (id, value) in short.sorted(by: { $0.key < $1.key }) {
            let known = Self.knownExceptions[id]
            #expect(known != nil, "new contrast failure: \(id) is \(value)")
            if let known { #expect(abs(known - value) < 0.006, "\(id) is \(value)") }
        }
        let stale = Set(Self.knownExceptions.keys).subtracting(short.keys)
        #expect(stale.isEmpty, "exceptions that now pass, remove them: \(stale.sorted())")
    }

    @Test func contrastMathMatchesKnownValues() {
        #expect(abs(HexColor.contrast(HexColor("#000000"), HexColor("#FFFFFF")) - 21) < 0.001)
        #expect(abs(HexColor.contrast(HexColor("#777777"), HexColor("#FFFFFF")) - 4.48) < 0.01)
    }
}
