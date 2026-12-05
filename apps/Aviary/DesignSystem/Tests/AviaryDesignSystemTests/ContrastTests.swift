import Testing

@testable import AviaryDesignSystem

/// Spec 4.8: text contrast is at least 4.5:1 in both appearances. Every text and background
/// pair the specification names is checked. The pairs that fell short with the
/// specification's own colour values were fixed in M6 (ruling S15, amendment C5).
@Suite struct ContrastTests {
    struct Pair: Hashable {
        let foreground: String
        let background: String
        let appearance: String
        var id: String { "\(appearance): \(foreground) on \(background)" }
    }

    private func color(_ name: String, _ appearance: String) -> HexColor? {
        guard let t = Tokens.allColors.first(where: { $0.name == name }) else { return nil }
        return appearance == "dark" ? t.darkColor : t.lightColor
    }

    /// Text colour on the surfaces it sits on (4.2 "Used for").
    private var pairs: [Pair] {
        var result: [Pair] = []
        let surfaces = ["bgWindow", "bgSidebar", "bgCard", "bgRaised", "bgPopover"]
        for appearance in ["dark", "light"] {
            for text in ["textPrimary", "textSecondary"] {
                for bg in surfaces {
                    result.append(Pair(foreground: text, background: bg, appearance: appearance))
                }
            }
            // Section headers (ACTIVE, RECENT) sit in the sidebar; checked on the content
            // surfaces too because the same token is used there.
            for bg in ["bgSidebar", "bgWindow", "bgCard", "bgRaised", "bgPopover"] {
                result.append(
                    Pair(foreground: "textTertiary", background: bg, appearance: appearance))
            }
            // Relaxed and degraded words in posture strips, rows and cards.
            for text in ["relaxed", "degraded"] {
                for bg in ["bgWindow", "bgCard", "bgRaised"] {
                    result.append(Pair(foreground: text, background: bg, appearance: appearance))
                }
            }
            // Selected sidebar item and popover row.
            result.append(
                Pair(foreground: "textPrimary", background: "accentMuted", appearance: appearance))
            // Error words inside a row.
            for bg in ["bgWindow", "bgCard"] {
                result.append(Pair(foreground: "errorWord", background: bg, appearance: appearance))
            }
            // Running pill.
            result.append(
                Pair(
                    foreground: "runningPillText", background: "runningPillBackground",
                    appearance: appearance))
            // Timeline badges.
            for type in Tokens.timelineTypes {
                result.append(
                    Pair(
                        foreground: type.badgeTextToken, background: type.badgeBackgroundToken,
                        appearance: appearance))
            }
        }
        return result
    }

    /// Pairs whose foreground is white text on a solid accent: Spec is silent on the label
    /// colour of primary buttons and selected pills, so white is assumed.
    private func whiteOnAccentContrasts() -> [(String, Double)] {
        var out: [(String, Double)] = []
        for appearance in ["dark", "light"] {
            for token in ["accent", "accentSelected"] {
                if let bg = color(token, appearance) {
                    out.append(
                        (
                            "\(appearance): white on \(token)",
                            HexColor.contrast(HexColor("#FFFFFF"), bg)
                        ))
                }
            }
        }
        return out
    }

    /// Known exceptions. Empty since M6 (ruling S15, amendment C5): every pair reaches 4.5:1.
    /// The test fails if a pair outside this list falls short, and also if a listed pair no
    /// longer falls short (the list would be stale).
    static let knownExceptions: [String: String] = [:]

    @Test func everyNamedPairReachesFourAndAHalf() {
        var failing: Set<String> = []
        for pair in pairs {
            guard let fg = color(pair.foreground, pair.appearance),
                let bg = color(pair.background, pair.appearance)
            else {
                Issue.record("unknown token in \(pair.id)")
                continue
            }
            if HexColor.contrast(fg, bg) < 4.5 { failing.insert(pair.id) }
        }
        let unexpected = failing.subtracting(Self.knownExceptions.keys)
        let stale = Set(Self.knownExceptions.keys).subtracting(failing)
        #expect(unexpected.isEmpty, "new contrast failures: \(unexpected.sorted())")
        #expect(stale.isEmpty, "exceptions that now pass, remove them: \(stale.sorted())")
    }

    @Test func whiteLabelsOnAccentReachFourAndAHalf() {
        for (name, ratio) in whiteOnAccentContrasts() {
            #expect(ratio >= 4.5, "\(name) is \(ratio)")
        }
    }

    /// Ruling L12 (amendment C40): the map's graphics reach 3:1 (WCAG 1.4.11) in both modes.
    /// The land border against the card behind the map, and both kinds of dot against the land.
    @Test func mapGraphicsReachThreeToOne() {
        let pairs = [("mapBorder", "bgCard"), ("mapDot", "mapLand"), ("relaxed", "mapLand")]
        for appearance in ["dark", "light"] {
            for (fgName, bgName) in pairs {
                guard let fg = color(fgName, appearance), let bg = color(bgName, appearance)
                else {
                    Issue.record("unknown token \(fgName) or \(bgName)")
                    continue
                }
                let ratio = HexColor.contrast(fg, bg)
                #expect(ratio >= 3, "\(appearance): \(fgName) on \(bgName) is \(ratio)")
            }
        }
    }

    /// Amendment C45: the advisor lane's marks reach 3:1 against the card in both modes.
    @Test func advisorLaneReachesThreeToOne() {
        for appearance in ["dark", "light"] {
            guard let fg = color("laneAdvisor", appearance), let bg = color("bgCard", appearance)
            else {
                Issue.record("unknown token laneAdvisor or bgCard")
                continue
            }
            let ratio = HexColor.contrast(fg, bg)
            #expect(ratio >= 3, "\(appearance): laneAdvisor on bgCard is \(ratio)")
        }
    }

    @Test func contrastMathMatchesKnownValues() {
        #expect(abs(HexColor.contrast(HexColor("#000000"), HexColor("#FFFFFF")) - 21) < 0.001)
        #expect(abs(HexColor.contrast(HexColor("#777777"), HexColor("#FFFFFF")) - 4.48) < 0.01)
    }

    @Test func theKnownExceptionListIsEmpty() {
        #expect(Self.knownExceptions.isEmpty)
    }
}
