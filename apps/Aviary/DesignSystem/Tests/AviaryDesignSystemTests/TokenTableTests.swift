import Foundation
import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// The solid colours of the design: `colour.aviary` and `kind`.
/// They are written out here on purpose and not read from
/// Tokens.swift, so a slip in either place shows as a failure.
private let solid: [(name: String, dark: String, light: String)] = [
    // Base
    ("bgWindow", "#0E1C24", "#F3F6F8"),
    ("bgSidebar", "#0A161D", "#E6EDF1"),
    ("bgCard", "#152731", "#FFFFFF"),
    ("bgRaised", "#1D3440", "#FFFFFF"),
    ("bgPopover", "#1D3440", "#FFFFFF"),
    ("field", "#0C1920", "#FFFFFF"),
    ("chosen", "#1C3441", "#D3E0E6"),
    ("separator", "#253B47", "#D9E2E7"),
    ("fieldBorder", "#6F8D9A", "#72868F"),
    ("focusRing", "#8CC8E0", "#17617C"),
    ("textPrimary", "#ECF3F6", "#0C2029"),
    ("textSecondary", "#A8BDC6", "#435A64"),
    ("textTertiary", "#8FA6B0", "#546A74"),
    ("accent", "#F5885D", "#FF8A5C"),
    ("accentHover", "#F79B76", "#F47A4A"),
    ("accentPressed", "#E2764B", "#EC6F3F"),
    ("onAccent", "#0C2029", "#0C2029"),
    ("mark", "#F5885D", "#C4481A"),
    ("link", "#8CC8E0", "#17617C"),
    ("info", "#8CC8E0", "#17617C"),
    ("relaxed", "#E3C063", "#7A5A00"),
    ("degraded", "#F48FA1", "#B0204A"),
    // Run states: good, warn, text-3, bad, warn
    ("stateRunning", "#7CCFA0", "#1B7345"),
    ("statePaused", "#E3C063", "#7A5A00"),
    ("stateCompleted", "#8FA6B0", "#546A74"),
    ("stateFailed", "#F48FA1", "#B0204A"),
    ("stateInterrupted", "#E3C063", "#7A5A00"),
    ("errorWord", "#F48FA1", "#B0204A"),
    // The parts of a chart
    ("data1", "#6BB3CC", "#1F6F8B"),
    ("data2", "#438AA4", "#5E9DB3"),
    ("data3", "#2F6377", "#A3C6D3"),
    ("data4", "#7F97A2", "#7A8F98"),
    // The six kinds
    ("kindSeaGround", "#1B3344", "#DCE9F2"),
    ("kindSeaWord", "#A3C9E4", "#26587A"),
    ("kindVioletGround", "#2E2644", "#E8E1F3"),
    ("kindVioletWord", "#C5B2E8", "#5E4390"),
    ("kindGreenGround", "#1A372D", "#DDEDE5"),
    ("kindGreenWord", "#9AD2B8", "#24644C"),
    ("kindSandGround", "#382F1D", "#F1E8D6"),
    ("kindSandWord", "#DCC38E", "#6E5219"),
    ("kindRoseGround", "#3D252F", "#F4E1E7"),
    ("kindRoseWord", "#E3AEC0", "#87405C"),
    ("kindSlateGround", "#293237", "#E4E8EA"),
    ("kindSlateWord", "#B4C1C7", "#47565D"),
]

/// The layered fills: name, dark, dark opacity, light, light opacity.
private let layered:
    [(name: String, dark: String, darkAlpha: Double, light: String, lightAlpha: Double)] = [
        ("rowHover", "#FFFFFF", 0.07, "#0C2029", 0.08),
        ("well", "#000000", 0.24, "#F3F6F8", 1),
        ("quiet", "#FFFFFF", 0.04, "#0C2029", 0.04),
        ("quietHover", "#FFFFFF", 0.07, "#0C2029", 0.08),
        ("scrim", "#040C10", 0.6, "#0C2029", 0.4),
    ]

@Suite struct TokenTableTests {
    private func token(_ name: String) -> ColorToken? {
        Tokens.allColors.first { $0.name == name }
    }

    @Test func solidColoursMatchTheDesign() {
        for row in solid {
            let t = token(row.name)
            #expect(t?.dark == row.dark, "\(row.name) dark")
            #expect(t?.light == row.light, "\(row.name) light")
            #expect(t?.isOpaque == true, "\(row.name) opacity")
        }
    }

    @Test func layeredFillsMatchTheDesign() {
        for row in layered {
            let t = token(row.name)
            #expect(t?.dark == row.dark, "\(row.name) dark")
            #expect(t?.light == row.light, "\(row.name) light")
            #expect(t?.darkAlpha == row.darkAlpha, "\(row.name) dark opacity")
            #expect(t?.lightAlpha == row.lightAlpha, "\(row.name) light opacity")
        }
    }

    /// The table holds the design's colours and no other; what the design took away is gone.
    @Test func tokenNamesAreUniqueAndComplete() {
        let names = Tokens.allColors.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(Set(names) == Set(solid.map(\.name) + layered.map(\.name)))
        #expect(CategoryKind.allCases.count == 6)
    }

    @Test func theLargestPartsHaveTheFirstColours() {
        #expect((0...3).map { DataPart.at($0).token } == ["data1", "data2", "data3", "data4"])
        // Everything after the third shares the fourth.
        #expect(DataPart.at(9) == .rest)
        #expect(DataPart.at(-1) == .first)
    }

    /// Every type of the Timeline has a kind or a state, and its colour is in the table.
    @Test func everyTimelineTypeHasAColour() {
        let names = Set(Tokens.allColors.map(\.name))
        for type in Tokens.timelineTypes { #expect(names.contains(type.markToken)) }
        func tone(_ word: String) -> TimelineTone? { Tokens.timelineType(word: word)?.tone }
        for word in ["USER", "CONTEXT"] { #expect(tone(word) == .kind(.sea)) }
        #expect(tone("ASSISTANT") == .kind(.violet))
        #expect(tone("TOOL") == .kind(.sand))
        #expect(tone("FILE") == .kind(.green))
        #expect(tone("ADVISOR") == .kind(.rose))
        for word in ["SYSTEM", "BROWSER"] { #expect(tone(word) == .kind(.slate)) }
        for word in ["BLOCKED", "ALERT"] { #expect(tone(word) == .state("degraded")) }
        #expect(tone("GAP") == .state("relaxed"))
    }

    @Test func aRunShowsItsState() {
        #expect(RunState.running.token == "stateRunning")
        #expect(RunState.paused.token == "statePaused")
        #expect(RunState.completed.token == "stateCompleted")
        #expect(RunState.failed.token == "stateFailed")
        #expect(RunState.interrupted.token == "stateInterrupted")
    }

    @Test func textStylesMatchTheDesign() {
        let rows: [(String, Double, TextWeight)] = [
            ("pageTitle", 27, .bold), ("dialogTitle", 20, .bold), ("brand", 20, .bold),
            ("metric", 24, .bold), ("cardTitle", 15, .semibold), ("pageSubtitle", 13, .regular),
            ("body", 13, .regular),
            ("bodyStrong", 13, .semibold), ("caption", 12, .regular), ("section", 12, .semibold),
            ("badge", 12, .semibold), ("mono", 12, .regular),
        ]
        #expect(Tokens.textStyles.map(\.name) == rows.map(\.0))
        for row in rows {
            let style = Tokens.textStyles.first { $0.name == row.0 }
            #expect(style?.size == row.1, "\(row.0) size")
            #expect(style?.weight == row.2, "\(row.0) weight")
        }
        // Nothing is smaller than 12 pt.
        #expect(Tokens.textStyles.filter { $0.size < 12 }.isEmpty)
        #expect(Tokens.textStyle("metric").tabularDigits)
        #expect(Tokens.textStyles.filter(\.monospaced).map(\.name) == ["mono"])
        #expect(
            Tokens.textStyles.filter(\.display).map(\.name)
                == ["pageTitle", "dialogTitle", "brand", "metric"])
        #expect(Tokens.textStyles.filter { $0.colorToken != nil }.map(\.name) == ["pageSubtitle"])
        #expect(Tokens.textStyle("pageSubtitle").colorToken == "textSecondary")
    }

    @Test func motionTokensAndReduceMotion() {
        #expect(Tokens.Motion.hover == 0.12)
        #expect(Tokens.Motion.open == 0.2)
        #expect(Tokens.Motion.move == 0.3)
        #expect(Animation.av(Tokens.Motion.hover, reduceMotion: true) == nil)
        #expect(Animation.av(Tokens.Motion.move, reduceMotion: true) == nil)
        #expect(Animation.av(Tokens.Motion.hover, reduceMotion: false) != nil)
    }

    @Test func layoutMatchesTheDesign() {
        #expect(Tokens.Spacing.steps == [4, 8, 12, 16, 24, 32, 48, 64])
        #expect(Tokens.Control.height == 32)
        #expect(Tokens.Reading.width == 560)
        #expect(Tokens.Spacing.contentPadding == 24)
        #expect(Tokens.Spacing.cardGap == 24)
        #expect(Tokens.RowHeight.timeline == 30)
        #expect(Tokens.RowHeight.runsList == 56)
        #expect(Tokens.RowHeight.sidebarActiveRun == 44)
        #expect(Tokens.RowHeight.sidebarItem == 28)
        #expect(Tokens.RowHeight.sidebarRow == 32)
        #expect(Tokens.RowHeight.sidebarRail == 72)
        #expect(Tokens.RowHeight.tableRow == 28)
        #expect(Tokens.RowHeight.row == 40)
        #expect(Tokens.RowHeight.rowTwo == 52)
        #expect(Tokens.Radius.card == 16)
        #expect(Tokens.Radius.dialog == 20)
        #expect(Tokens.Radius.capsule == 999)
        #expect(Tokens.Radius.pill == Tokens.Radius.capsule)
        #expect(Tokens.Radius.tabPill == Tokens.Radius.capsule)
        #expect(Tokens.Radius.row == 10)
        #expect(Tokens.Radius.field == 10)
        #expect(Tokens.Radius.iconButton == Tokens.Radius.capsule)
        #expect(Tokens.Control.badge == 22)
        #expect(Tokens.Radius.laneMark == 3)
        #expect(Tokens.Sidebar.width == 220)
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
        #expect(RunState.queued.symbol == "hourglass.circle")
        #expect(RunState.starting.symbol == "circle.dotted")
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

    /// One icon for one thing: no two things look alike, and each symbol exists.
    @Test func everyThingHasAnIconOfItsOwn() {
        let symbols = Tokens.Icons.Thing.allCases.map(\.symbol)
        #expect(Set(symbols).count == symbols.count)
        for symbol in symbols {
            #expect(
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil,
                "\(symbol)")
        }
        #expect(Tokens.timelineType(word: "NET")?.symbol == Tokens.Icons.Thing.network.symbol)
        #expect(Tokens.timelineType(word: "BROWSER")?.symbol == Tokens.Icons.Thing.browser.symbol)
    }

    @Test func iconsMatchSection47() {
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
