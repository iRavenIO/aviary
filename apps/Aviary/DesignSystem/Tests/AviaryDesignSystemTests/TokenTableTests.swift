import Foundation
import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// Hand-copied from specification tables 4.2 and 4.3. It is written out here on purpose and
/// not derived from Tokens.swift, so a typing slip in either place shows as a failure.
private let fixture42: [(name: String, dark: String, light: String)] = [
    ("bgWindow", "#14151F", "#FFFFFF"),
    ("bgSidebar", "#151720", "#F4F3F8"),
    ("bgCard", "#1D202E", "#F5F4FA"),
    ("bgRaised", "#212430", "#ECEBF3"),
    ("bgPopover", "#161D30", "#FFFFFF"),
    ("separator", "#262837", "#E2E1EA"),
    ("textPrimary", "#F0F2F3", "#1B1C24"),
    ("textSecondary", "#A8AEB4", "#5E6270"),
    ("errorWord", "#F96C5A", "#B64F42"),
    ("textTertiary", "#8A8E99", "#686A73"),
    ("accent", "#6335C4", "#5B2FC2"),
    ("accentSelected", "#5A41AD", "#6A4FD0"),
    ("accentMuted", "#3E2E74", "#E7E1FA"),
    ("accentChart", "#8E5BEB", "#6B3FD4"),
    ("relaxed", "#E5C04A", "#866500"),
    ("degraded", "#F4675A", "#C2352A"),
]

/// Section 4.3: state squares, agent colours, running pill, error words (one value for both
/// appearances).
private let fixture43Single: [(name: String, hex: String)] = [
    ("statePaused", "#E5C04A"),
    ("stateCompleted", "#9296A1"),
    ("stateFailed", "#F4675A"),
    ("stateInterrupted", "#E7862F"),
    ("agentClaudeCode", "#5EC15C"),
    ("agentCodex", "#5198FB"),
    ("agentDroid", "#3FC1C9"),
    ("agentCustom1", "#E5B03A"),
    ("agentCustom2", "#E06C9F"),
    ("agentCustom3", "#9AA0FF"),
    ("agentCustom4", "#7CC4FF"),
    ("agentCustom5", "#C3E88D"),
    ("runningPillText", "#5EC15C"),
    ("runningPillBackground", "#152C24"),
]

/// Section 4.3 timeline table: stem, badge background (dark), badge text (dark), lane colour.
private let fixtureTimeline: [(stem: String, bg: String, text: String, lane: String?)] = [
    ("System", "#32343A", "#E8E9EE", "#ABB0B9"),
    ("User", "#253963", "#8AB4FF", "#5294F4"),
    ("Context", "#1D3424", "#7DED93", "#5BB85F"),
    ("Assistant", "#322940", "#C9B5F2", "#8F62C4"),
    ("Tool", "#261F19", "#FFB13F", "#E7862F"),
    ("Process", "#1E2A33", "#7FD3E8", nil),
    ("File", "#2A2A1C", "#E5D07A", nil),
    ("Net", "#1C2633", "#8FB8E8", nil),
    ("Blocked", "#3A1E1E", "#FF7A6B", "#F14E4F"),
    ("Apply", "#3A1F31", "#F59AC9", "#D86FA8"),
    ("Gap", "#2E2A1A", "#E5C04A", "#E5C04A"),
    ("Alert", "#CF4344", "#FFFFFF", "#F14E4F"),
]

/// The world map tokens. Amendment C40 (ruling L12) adds them to table 4.2.
private let fixtureMap: [(name: String, dark: String, light: String)] = [
    ("mapLand", "#3A4058", "#C9C7D6"),
    ("mapBorder", "#6A7394", "#86839A"),
    ("mapDot", "#A27BF0", "#5B2FC2"),
]

/// The frame colours of the design refresh plan, section 3.1, with Preen's values
/// (`PreenUI/Theme.swift`, `Palette`): name, dark, dark opacity, light, light opacity.
private let fixtureFrame:
    [(name: String, dark: String, darkAlpha: Double, light: String, lightAlpha: Double)] = [
        ("glow", "#6335C4", 0.30, "#5B2FC2", 0.07),
        // The window's one ground (owner's review of 6 December 2026): Preen's `glowFaint`
        // and `sidebarTint`, and its `dialogShadow` softened for cards.
        ("glowFaint", "#8E5BEB", 0.10, "#58E4EF", 0.06),
        ("sidebarTint", "#000000", 0.28, "#F4F3F8", 0.55),
        ("cardShadow", "#000000", 0.35, "#000000", 0.08),
        ("edge", "#FFFFFF", 0.12, "#000000", 0.06),
        ("edgeFaint", "#FFFFFF", 0.03, "#000000", 0.02),
        ("rowHover", "#FFFFFF", 0.09, "#000000", 0.06),
        ("selection", "#FFFFFF", 0.10, "#E7E1FA", 1),
        ("fieldBorder", "#6A7394", 1, "#86839A", 1),
        ("focusRing", "#9EC7FF", 1, "#2F6FD0", 1),
    ]

/// Preen's category tints (`PreenUI/Theme.swift`, `Tint`), one value in both appearances.
private let fixtureTints: [(name: String, hex: String)] = [
    ("tintPink", "#EC4899"), ("tintOrange", "#F97316"), ("tintBrown", "#B7793F"),
    ("tintBlue", "#3B82F6"), ("tintSky", "#0EA5E9"), ("tintCyan", "#06B6D4"),
    ("tintTeal", "#14B8A6"), ("tintIndigo", "#6366F1"), ("tintViolet", "#8B5CF6"),
    ("tintPurple", "#A855F7"), ("tintSlate", "#64748B"), ("tintAmber", "#F5A524"),
]

/// The effort scale of ruling G11: green, teal, blue (normal), amber, red.
private let fixtureEffort: [(dark: String, light: String)] = [
    ("#72E09E", "#2E8B4E"), ("#4FD1C5", "#0E7C86"), ("#80B3FF", "#2F6FD0"),
    ("#FFC75C", "#9A6A00"), ("#F4675A", "#C2352A"),
]

@Suite struct TokenTableTests {
    private func token(_ name: String) -> ColorToken? {
        Tokens.allColors.first { $0.name == name }
    }

    @Test func table42MatchesTheSpecification() {
        for row in fixture42 {
            let t = token(row.name)
            #expect(t?.dark == row.dark, "\(row.name) dark")
            #expect(t?.light == row.light, "\(row.name) light")
        }
    }

    @Test func mapTokensMatchAmendmentC40() {
        for row in fixtureMap {
            let t = token(row.name)
            #expect(t?.dark == row.dark, "\(row.name) dark")
            #expect(t?.light == row.light, "\(row.name) light")
        }
    }

    @Test func frameColoursMatchPreen() {
        for row in fixtureFrame {
            let t = token(row.name)
            #expect(t?.dark == row.dark, "\(row.name) dark")
            #expect(t?.light == row.light, "\(row.name) light")
            #expect(t?.darkAlpha == row.darkAlpha, "\(row.name) dark opacity")
            #expect(t?.lightAlpha == row.lightAlpha, "\(row.name) light opacity")
        }
    }

    @Test func categoryTintsMatchPreen() {
        #expect(CategoryTint.allCases.count == 12)
        #expect(CategoryTint.allCases.map(\.tokenName) == fixtureTints.map(\.name))
        for row in fixtureTints {
            let t = token(row.name)
            #expect(t?.dark == row.hex && t?.light == row.hex, "\(row.name)")
            #expect(t?.isOpaque == true, "\(row.name) opacity")
        }
    }

    @Test func effortScaleRunsFromGreenOverBlueToRed() {
        #expect(Tokens.effortColors.count == fixtureEffort.count)
        for (level, row) in fixtureEffort.enumerated() {
            let t = Tokens.effortLevel(level)
            #expect(t.name == "effortLevel\(level)")
            #expect(t.dark == row.dark && t.light == row.light, "effortLevel\(level)")
            #expect(token(t.name) == t)
        }
        // Out of range clamps to the ends.
        #expect(Tokens.effortLevel(-1).name == "effortLevel0")
        #expect(Tokens.effortLevel(9).name == "effortLevel4")
    }

    @Test func table43MatchesTheSpecification() {
        for row in fixture43Single {
            let t = token(row.name)
            #expect(t?.dark == row.hex, "\(row.name) dark")
            #expect(t?.light == row.hex, "\(row.name) light")
        }
        for row in fixtureTimeline {
            #expect(token("badge\(row.stem)Background")?.dark == row.bg, "\(row.stem) bg")
            #expect(token("badge\(row.stem)Text")?.dark == row.text, "\(row.stem) text")
            #expect(token("lane\(row.stem)")?.dark == row.lane, "\(row.stem) lane")
        }
        #expect(token("laneToolFailed")?.dark == "#F14E4F")
    }

    @Test func tokenNamesAreUniqueAndComplete() {
        let names = Tokens.allColors.map(\.name)
        #expect(Set(names).count == names.count)
        // Plus laneToolFailed, laneAdvisor and stateRunning, which have no row in the fixtures.
        let expected =
            fixture42.count + fixture43Single.count + 2 * fixtureTimeline.count
            + fixtureTimeline.filter { $0.lane != nil }.count + 1 + 1 + 1 + fixtureMap.count
            + fixtureFrame.count + fixtureTints.count + fixtureEffort.count
        #expect(names.count == expected)
    }

    @Test func lightBadgeColoursFollowTheDerivationRule() {
        for type in Tokens.timelineTypes where !type.fixedInBothAppearances {
            let light = type.badgeColorsLight
            let expectedBackground = HexColor(type.badgeTextDark)
                .over(HexColor("#FFFFFF"), opacity: 0.14)
            #expect(light.background == expectedBackground.hex, "\(type.word) background")
            #expect(
                HexColor.contrast(HexColor(light.text), HexColor(light.background)) >= 4.5,
                "\(type.word) text contrast")
        }
    }

    @Test func typographyMatchesTable44() {
        // Design refresh plan, section 3.1: metric is now bold (was semibold), and pageTitle
        // and pageSubtitle are new.
        let rows: [(String, Double, TextWeight, Bool, Double)] = [
            ("title", 17, .semibold, false, 0), ("brand", 17, .semibold, false, 0),
            ("body", 13, .regular, false, 0), ("bodyStrong", 13, .medium, false, 0),
            ("caption", 11, .regular, false, 0), ("section", 11, .semibold, true, 0.6),
            ("badge", 10, .semibold, true, 0.5), ("metric", 22, .bold, false, 0),
            ("mono", 12, .regular, false, 0), ("pageTitle", 26, .semibold, false, 0),
            ("pageSubtitle", 13, .regular, false, 0),
        ]
        #expect(Tokens.textStyles.count == rows.count)
        for row in rows {
            let style = Tokens.textStyles.first { $0.name == row.0 }
            #expect(style?.size == row.1, "\(row.0) size")
            #expect(style?.weight == row.2, "\(row.0) weight")
            #expect(style?.uppercase == row.3, "\(row.0) uppercase")
            #expect(style?.tracking == row.4, "\(row.0) tracking")
        }
        #expect(Tokens.textStyle("metric").tabularDigits)
        #expect(Tokens.textStyle("mono").monospaced)
        // Rounded: the metric and the page title only.
        #expect(
            Tokens.textStyles.filter(\.rounded).map(\.name).sorted() == ["metric", "pageTitle"])
        #expect(Tokens.textStyle("pageSubtitle").colorToken == "textSecondary")
        #expect(Tokens.textStyles.filter { $0.colorToken != nil }.map(\.name) == ["pageSubtitle"])
    }

    /// Design refresh plan, section 3.1: hover and selection 0.18 s, rise-in 0.3 s, and no
    /// animation under Reduce Motion.
    @Test func motionTokensAndReduceMotion() {
        #expect(Tokens.Motion.hover == 0.18)
        #expect(Tokens.Motion.riseIn == 0.3)
        #expect(Animation.av(Tokens.Motion.hover, reduceMotion: true) == nil)
        #expect(Animation.av(Tokens.Motion.riseIn, reduceMotion: true) == nil)
        #expect(Animation.av(Tokens.Motion.hover, reduceMotion: false) != nil)
    }

    @Test func layoutMatchesSection45() {
        #expect(Tokens.Spacing.steps == [4, 8, 12, 16, 24])
        // Design refresh plan, section 3.1: content padding 20 to 24, card gap 12 to 16.
        #expect(Tokens.Spacing.contentPadding == 24)
        #expect(Tokens.Spacing.cardGap == 16)
        #expect(Tokens.RowHeight.timeline == 30)
        #expect(Tokens.RowHeight.runsList == 56)
        #expect(Tokens.RowHeight.sidebarActiveRun == 44)
        #expect(Tokens.RowHeight.sidebarItem == 28)
        #expect(Tokens.RowHeight.sidebarRow == 32)
        #expect(Tokens.RowHeight.sidebarRail == 48)
        #expect(Tokens.RowHeight.tableRow == 28)
        #expect(Tokens.RowHeight.postureStrip == 36)
        // Design refresh plan, section 3.1: card 10 to 16, pill and tab pill 8 to a full
        // capsule, row and field 10.
        #expect(Tokens.Radius.card == 16)
        #expect(Tokens.Radius.capsule >= 500)
        #expect(Tokens.Radius.pill == Tokens.Radius.capsule)
        #expect(Tokens.Radius.tabPill == Tokens.Radius.capsule)
        #expect(Tokens.Radius.row == 10)
        #expect(Tokens.Radius.field == 10)
        #expect(Tokens.Radius.iconButton == 8)
        #expect(Tokens.Radius.badge == 5)
        #expect(Tokens.Radius.statusSquare == 3)
        #expect(Tokens.StatusSquareMetrics.size == 14)
        #expect(Tokens.Sidebar.width == 240)
        #expect(Tokens.Sidebar.minimumWidth == 220)
        #expect(Tokens.Sidebar.maximumWidth == 300)
        #expect(Tokens.Window.initialWidth == 1280 && Tokens.Window.initialHeight == 800)
        #expect(Tokens.Window.minimumWidth == 1024 && Tokens.Window.minimumHeight == 680)
    }

    @Test func statesChangeStatusAndPostureWords() {
        #expect(
            RunState.allCases.map(\.word) == [
                "Queued", "Starting", "Running", "Paused", "Completed", "Failed", "Interrupted",
            ])
        #expect(RunState.queued.symbol == "hourglass")
        #expect(RunState.starting.showsSpinner && RunState.starting.symbol == nil)
        #expect(RunState.paused.symbol == "pause.circle")
        #expect(RunState.interrupted.symbol == "stop.circle")
        #expect(ChangeStatus.none.chipText() == "No changes")
        #expect(ChangeStatus.pending.chipText(toReview: 12) == "12 to review")
        #expect(ChangeStatus.partial.chipText(toReview: 3, applied: 9) == "9 applied · 3 to review")
        #expect(ChangeStatus.applied.chipText(applied: 12) == "Applied 12")
        #expect(
            ChangeStatus.applied.chipText(applied: 12, automatically: true)
                == "Applied automatically 12")
        #expect(ChangeStatus.discarded.chipText() == "Discarded")
        #expect(ChangeStatus.direct.chipText(applied: 12) == "Written directly · 12")
        #expect(ChangeStatus.direct.symbol == "pencil.line")
        #expect(PostureChoices.networkAllowlist(rules: 6).word == "Allowlist · 6 rules")
        #expect(PostureChoices.monitoringGaps(2).word == "Gaps: 2")
        #expect(PostureChoices.monitoringMetadataOnly(flows: 14).word == "Metadata only: 14 flows")
        #expect(
            PostureChoices.guestDeclared(name: "dev", hasSudo: true).symbol == "person.badge.key")
    }

    @Test func iconsMatchSection47() {
        #expect(
            Tokens.Icons.sidebar.map(\.symbol) == [
                "play.square", "clock", "folder.badge.gearshape", "brain.head.profile",
                "server.rack", "gearshape",
            ])
        #expect(
            Tokens.Icons.runTabs.map(\.symbol) == [
                "list.bullet", "chart.bar.xaxis", "folder", "network", "doc.plaintext",
                "info.circle",
            ])
        #expect(
            Tokens.Icons.menuBarActions.map(\.symbol) == [
                "arrow.up.forward.app", "arrow.clockwise", "gearshape", "power",
            ])
    }

    // MARK: Colors.xcassets on disk

    /// The catalogue in the source tree, found from this file so it works under `swift test`.
    private var catalogURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // AviaryDesignSystemTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // DesignSystem
            .appendingPathComponent("Colors.xcassets", isDirectory: true)
    }

    @Test func catalogOnDiskMatchesTheTable() throws {
        let fm = FileManager.default
        #expect(
            try String(
                contentsOf: catalogURL.appendingPathComponent("Contents.json"), encoding: .utf8)
                == Tokens.catalogJSON)
        for token in Tokens.allColors {
            let url = catalogURL.appendingPathComponent("\(token.name).colorset/Contents.json")
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text == Tokens.colorsetJSON(for: token), "\(token.name) differs")
        }
        let onDisk = try fm.contentsOfDirectory(atPath: catalogURL.path)
            .filter { $0.hasSuffix(".colorset") }
        #expect(Set(onDisk) == Set(Tokens.allColors.map { "\($0.name).colorset" }))
    }

    @Test func catalogJSONIsReadableBackToTheSameHex() throws {
        for token in Tokens.allColors {
            let data = Data(Tokens.colorsetJSON(for: token).utf8)
            let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let colors = try #require(root["colors"] as? [[String: Any]])
            #expect(colors.count == 2)
            func alpha(_ entry: [String: Any]) -> Double? {
                guard let color = entry["color"] as? [String: Any],
                    let c = color["components"] as? [String: String]
                else { return nil }
                return c["alpha"].flatMap(Double.init)
            }
            func hex(_ entry: [String: Any]) -> String? {
                guard let color = entry["color"] as? [String: Any],
                    let c = color["components"] as? [String: String],
                    let r = c["red"].flatMap({ Int($0.dropFirst(2), radix: 16) }),
                    let g = c["green"].flatMap({ Int($0.dropFirst(2), radix: 16) }),
                    let b = c["blue"].flatMap({ Int($0.dropFirst(2), radix: 16) })
                else { return nil }
                return HexColor(red: r, green: g, blue: b).hex
            }
            let light = colors.first { $0["appearances"] == nil }
            let dark = colors.first { $0["appearances"] != nil }
            #expect(light.flatMap(hex) == token.light, "\(token.name) light")
            #expect(dark.flatMap(hex) == token.dark, "\(token.name) dark")
            #expect(light.flatMap(alpha) == token.lightAlpha, "\(token.name) light opacity")
            #expect(dark.flatMap(alpha) == token.darkAlpha, "\(token.name) dark opacity")
        }
    }
}
