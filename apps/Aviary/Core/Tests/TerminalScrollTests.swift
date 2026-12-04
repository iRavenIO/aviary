import Testing

@testable import AviaryAppCore

/// Ruling L10: what the wheel does, as iTerm2 does it.
@Suite struct TerminalScrollTests {
    @Test func withMouseReportingTheWheelSendsReports() {
        #expect(
            TerminalScroll.action(
                lines: 3, mouseReporting: true, alternateScreen: true, applicationCursor: false)
                == .report(buttonFlags: 64, count: 3))
        #expect(
            TerminalScroll.action(
                lines: -2, mouseReporting: true, alternateScreen: false, applicationCursor: true)
                == .report(buttonFlags: 65, count: 2))
    }

    @Test func reportsCarryModifiersOnlyWhenTheModeSendsThem() {
        #expect(
            TerminalScroll.action(
                lines: 1, mouseReporting: true, alternateScreen: true, applicationCursor: false,
                modifiers: [.shift, .control]) == .report(buttonFlags: 64 | 4 | 16, count: 1))
        #expect(
            TerminalScroll.action(
                lines: 1, mouseReporting: true, alternateScreen: true, applicationCursor: false,
                modifiers: [.meta], sendsModifiers: false) == .report(buttonFlags: 64, count: 1))
    }

    @Test func theAlternateScreenWithoutReportingGetsArrowKeys() {
        #expect(
            TerminalScroll.action(
                lines: 2, mouseReporting: false, alternateScreen: true, applicationCursor: false)
                == .keys([0x1B, 0x5B, 0x41, 0x1B, 0x5B, 0x41]))
        #expect(
            TerminalScroll.action(
                lines: -1, mouseReporting: false, alternateScreen: true, applicationCursor: false)
                == .keys([0x1B, 0x5B, 0x42]))
    }

    @Test func applicationCursorModeSendsSS3Arrows() {
        #expect(
            TerminalScroll.action(
                lines: 1, mouseReporting: false, alternateScreen: true, applicationCursor: true)
                == .keys([0x1B, 0x4F, 0x41]))
        #expect(
            TerminalScroll.action(
                lines: -2, mouseReporting: false, alternateScreen: true, applicationCursor: true)
                == .keys([0x1B, 0x4F, 0x42, 0x1B, 0x4F, 0x42]))
    }

    @Test func otherwiseTheScrollbackMoves() {
        #expect(
            TerminalScroll.action(
                lines: 4, mouseReporting: false, alternateScreen: false, applicationCursor: true)
                == .scrollback(lines: 4))
        #expect(
            TerminalScroll.action(
                lines: -4, mouseReporting: false, alternateScreen: false, applicationCursor: false)
                == .scrollback(lines: -4))
        #expect(
            TerminalScroll.action(
                lines: 0, mouseReporting: true, alternateScreen: true, applicationCursor: false)
                == .none)
    }

    @Test func aFlickIsHeldToTheMost() {
        let most = TerminalScroll.maxLinesPerEvent
        #expect(
            TerminalScroll.action(
                lines: 10_000, mouseReporting: true, alternateScreen: true,
                applicationCursor: false) == .report(buttonFlags: 64, count: most))
        var rest = 0.0
        #expect(
            TerminalScroll.lines(deltaY: 1e9, precise: false, lineHeight: 14, remainder: &rest)
                == most)
        rest = 0
        #expect(
            TerminalScroll.lines(
                deltaY: .infinity, precise: false, lineHeight: 14, remainder: &rest)
                == 0)
    }

    @Test func trackpadDeltasAddUpToWholeLines() {
        var rest = 0.0
        #expect(
            TerminalScroll.lines(deltaY: 5, precise: true, lineHeight: 10, remainder: &rest) == 0)
        #expect(
            TerminalScroll.lines(deltaY: 7, precise: true, lineHeight: 10, remainder: &rest) == 1)
        #expect(abs(rest - 0.2) < 1e-9)
        // A turn drops what was left of the other way.
        #expect(
            TerminalScroll.lines(deltaY: -15, precise: true, lineHeight: 10, remainder: &rest) == -1
        )
        #expect(abs(rest + 0.5) < 1e-9)
    }

    @Test func wheelDeltasAreLines() {
        var rest = 0.0
        #expect(
            TerminalScroll.lines(deltaY: 3, precise: false, lineHeight: 10, remainder: &rest) == 3)
        #expect(
            TerminalScroll.lines(deltaY: -1, precise: false, lineHeight: 10, remainder: &rest) == -1
        )
    }

    /// The X10 encoding has one byte for a position: SwiftTerm traps past column or row 222, so
    /// a report there is skipped and a malformed one is never sent.
    @Test func aReportBeyondWhatX10CanCarryIsSkipped() {
        #expect(TerminalScroll.reportable(col: 0, row: 0))
        #expect(TerminalScroll.reportable(col: 222, row: 222))
        #expect(!TerminalScroll.reportable(col: 223, row: 0))
        #expect(!TerminalScroll.reportable(col: 0, row: 223))
        #expect(!TerminalScroll.reportable(col: -1, row: 0))
    }
}
