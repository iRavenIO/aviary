import Foundation
import Testing

@testable import aviary

/// A clock the test moves by hand.
final class ScriptedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64 = 1_000_000_000

    func advance(milliseconds: UInt64) { lock.withLock { now += milliseconds * 1_000_000 } }

    var clock: TerminalClock { TerminalClock { [self] in lock.withLock { now } } }
}

/// A writer that keeps what was written.
final class RecordingWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []

    var writer: TerminalWriter {
        TerminalWriter { [self] text in lock.withLock { parts.append(text) } }
    }
    var text: String { lock.withLock { parts.joined() } }
    var writes: [String] { lock.withLock { parts } }
}

private let esc = "\u{1B}"
private let tty = ["TERM": "xterm-256color"]

@Suite struct TerminalStyleTests {
    @Test func aTerminalWithAColourTermIsStyled() {
        let style = TerminalStyle.decide(environment: tty, isTerminal: true, width: 100)
        #expect(style == TerminalStyle(styled: true, width: 100))
    }

    @Test func pipedOutputIsPlainWithNoWidth() {
        let style = TerminalStyle.decide(environment: tty, isTerminal: false, width: 100)
        #expect(style == .plain)
    }

    @Test(arguments: [
        ["TERM": "xterm", "NO_COLOR": "1"],
        ["TERM": "dumb"],
        ["TERM": ""],
        [:],
        ["TERM": "xterm", "AVIARY_PLAIN": "1"],
    ])
    func environmentAsksForPlain(_ environment: [String: String]) {
        let style = TerminalStyle.decide(environment: environment, isTerminal: true, width: 80)
        #expect(!style.styled)
        #expect(style.width == 80)
    }

    @Test func emptyNoColorAndZeroPlainDoNotCount() {
        let environment = ["TERM": "xterm", "NO_COLOR": "", "AVIARY_PLAIN": "0"]
        #expect(TerminalStyle.decide(environment: environment, isTerminal: true, width: 80).styled)
    }

    @Test func theFlagAsksForPlain() {
        let style = TerminalStyle.decide(
            environment: tty, isTerminal: true, width: 80, plainFlag: true)
        #expect(!style.styled)
    }

    @Test func styledRolesAreGolden() {
        let style = TerminalStyle(styled: true, width: 80)
        #expect(style.title("A") == "\(esc)[1mA\(esc)[0m")
        #expect(style.heading("A") == "\(esc)[1;36mA\(esc)[0m")
        #expect(style.muted("A") == "\(esc)[2mA\(esc)[0m")
        #expect(style.accent("A") == "\(esc)[93mA\(esc)[0m")
        #expect(style.key("A") == "\(esc)[7mA\(esc)[0m")
        #expect(style.success("Built.") == "\(esc)[32m✓\(esc)[0m Built.")
        #expect(style.warning("Slow.") == "\(esc)[33mWarning:\(esc)[0m Slow.")
        #expect(style.failure("Broke.") == "\(esc)[31mError:\(esc)[0m Broke.")
    }

    @Test func plainRolesAreBareAndOutcomesKeepAWord() {
        let style = TerminalStyle.plain
        for role in TerminalStyle.Role.allCases {
            #expect(style.paint("A", role) == "A")
        }
        #expect(style.success("Built.") == "ok: Built.")
        #expect(style.warning("Slow.") == "warning: Slow.")
        #expect(style.failure("Broke.") == "failed: Broke.")
    }
}

@Suite struct TextTableTests {
    private let columns = [
        TextTable.Column("RUN", shrinks: false), TextTable.Column("STATE"),
        TextTable.Column("SIZE", alignment: .right), TextTable.Column("FOLDER"),
    ]
    private let rows = [
        ["run-1", "running", "12", "/Users/someone/projects/a-rather-long-project-name/subfolder"],
        ["run-22", "stopped", "3456", "/tmp/x"],
    ]

    private func table() -> TextTable { TextTable(columns: columns, rows: rows) }

    @Test func pipedHasNoWidthAndCutsNothing() {
        let text = table().render(style: .plain)
        #expect(
            text == """
                RUN     STATE    SIZE  FOLDER
                run-1   running    12  /Users/someone/projects/a-rather-long-project-name/subfolder
                run-22  stopped  3456  /tmp/x
                """)
        #expect(!text.contains(esc))
    }

    @Test func width40CutsTheWidestColumnWithAnEllipsis() {
        let lines = table().lines(style: TerminalStyle(styled: false, width: 40))
        #expect(
            lines == [
                "RUN     STATE    SIZE  FOLDER",
                "run-1   running    12  /Users/someone/p…",
                "run-22  stopped  3456  /tmp/x",
            ])
        #expect(lines.allSatisfy { TextWidth.of($0) <= 40 })
    }

    @Test func width80CutsLessAndWidth200NotAtAll() {
        let at80 = table().lines(style: TerminalStyle(styled: false, width: 80))
        #expect(
            at80[1]
                == "run-1   running    12  /Users/someone/projects/a-rather-long-project-name/subfo…"
        )
        #expect(at80.allSatisfy { TextWidth.of($0) <= 80 })
        let at200 = table().render(style: TerminalStyle(styled: false, width: 200))
        #expect(at200 == table().render(style: .plain))
    }

    @Test func aVeryNarrowWidthStopsAtTheFloors() {
        let lines = table().lines(style: TerminalStyle(styled: false, width: 10))
        // RUN never shrinks; the others stop at their titles.
        #expect(lines[0] == "RUN     STATE  SIZE  FOLDER")
        #expect(lines[1] == "run-1   runn…    12  /User…")
    }

    @Test func styledIsGolden() {
        let small = TextTable(
            columns: [TextTable.Column("ID"), TextTable.Column("STATE", role: .muted)],
            rows: [["a", "on"]])
        let text = small.render(style: TerminalStyle(styled: true, width: 80))
        #expect(
            text == "\(esc)[1;36mID\(esc)[0m  \(esc)[1;36mSTATE\(esc)[0m\n"
                + "a   \(esc)[2mon\(esc)[0m")
    }

    @Test func untrustedCellsAreCleaned() {
        let evil = TextTable(
            columns: [TextTable.Column("NAME"), TextTable.Column("NOTE")],
            rows: [["x\(esc)[31mred\(esc)]0;title\u{07}", "line one\nline two\tend"]])
        for style in [TerminalStyle.plain, TerminalStyle(styled: false, width: 40)] {
            let text = evil.render(style: style)
            #expect(!text.contains(esc))
            #expect(text.split(separator: "\n").count == 2)
            #expect(text.hasSuffix("xred  line one line two end"))
        }
        let styled = evil.render(style: TerminalStyle(styled: true, width: 40))
        #expect(!styled.contains("\(esc)]"))
        #expect(!styled.contains("\(esc)[31m"))
        #expect(styled.split(separator: "\n").count == 2)
    }

    @Test func wideCharactersCountTwoColumns() {
        let wide = TextTable(
            columns: [TextTable.Column("A"), TextTable.Column("B")],
            rows: [["日本", "x"], ["ab", "y"]])
        #expect(wide.lines(style: .plain) == ["A     B", "日本  x", "ab    y"])
        #expect(TextWidth.truncate("日本語です", to: 5) == "日本…")
        #expect(TextWidth.of("e\u{301}") == 1)
    }
}

@Suite struct SpinnerViewTests {
    private func make(_ style: TerminalStyle) -> (SpinnerView, ScriptedClock, RecordingWriter) {
        let clock = ScriptedClock()
        let out = RecordingWriter()
        let view = SpinnerView(
            sentence: "Building the image", style: style, clock: clock.clock, writer: out.writer)
        return (view, clock, out)
    }

    @Test func aQuickActionShowsOnlyTheResult() {
        for style in [TerminalStyle.plain, TerminalStyle(styled: true, width: 80)] {
            let (view, clock, out) = make(style)
            view.start()
            clock.advance(milliseconds: 299)
            view.tick()
            view.finish(.success, "Image built.")
            #expect(out.writes.count == 1)
            #expect(out.text.hasSuffix("Image built.\n"))
        }
    }

    @Test func plainHasOneLinePerChangeAndNoEscapeOrCarriageReturn() {
        let (view, clock, out) = make(.plain)
        view.start()
        clock.advance(milliseconds: 300)
        view.tick()
        clock.advance(milliseconds: 80)
        view.tick()
        view.update(sentence: "Copying the disk")
        view.tick()
        view.finish(.failure, "The build stopped.")
        #expect(
            out.text == "Building the image...\nCopying the disk...\nfailed: The build stopped.\n")
        #expect(!out.text.contains(esc))
        #expect(!out.text.contains("\r"))
    }

    @Test func styledRedrawsInPlaceAndEndsWithOneLine() {
        let (view, clock, out) = make(TerminalStyle(styled: true, width: 80))
        view.start()
        clock.advance(milliseconds: 300)
        view.tick()
        clock.advance(milliseconds: 80)
        view.tick()
        view.finish(.success, "Image built.")
        #expect(
            out.writes == [
                "\r\(esc)[2K\(esc)[93m⠋\(esc)[0m Building the image",
                "\r\(esc)[2K\(esc)[93m⠙\(esc)[0m Building the image",
                "\r\(esc)[2K\(esc)[32m✓\(esc)[0m Image built.\n",
            ])
    }

    @Test func nothingIsWrittenAfterFinish() {
        let (view, clock, out) = make(.plain)
        view.start()
        view.finish(.warning, "Done with a warning.")
        clock.advance(milliseconds: 1000)
        view.tick()
        view.update(sentence: "Late")
        view.finish(.success, "Again")
        #expect(out.text == "warning: Done with a warning.\n")
    }
}

@Suite struct StepBarViewTests {
    private let titles = ["Fetch the base", "Copy the disk", "Seal"]

    private func make(_ style: TerminalStyle) -> (StepBarView, ScriptedClock, RecordingWriter) {
        let clock = ScriptedClock()
        let out = RecordingWriter()
        let view = StepBarView(titles: titles, style: style, clock: clock.clock, writer: out.writer)
        return (view, clock, out)
    }

    @Test func renderingIsPure() {
        let steps = [
            StepBar.Step("A", state: .done), StepBar.Step("B", state: .active),
            StepBar.Step("C"), StepBar.Step("D", state: .failed),
        ]
        #expect(
            StepBar.lines(steps, tick: 1, style: TerminalStyle(styled: true, width: 80)) == [
                "\(esc)[32m✓\(esc)[0m A  \(esc)[32mdone\(esc)[0m",
                "\(esc)[93m⠙\(esc)[0m B",
                "\(esc)[2m·\(esc)[0m \(esc)[2mC\(esc)[0m",
                "\(esc)[31m✗\(esc)[0m D  \(esc)[31mfailed\(esc)[0m",
            ])
        #expect(StepBar.plainLine(steps, index: 0) == "done: step 1 of 4: A")
        #expect(StepBar.plainLine(steps, index: 1) == "step 2 of 4: B...")
        #expect(StepBar.plainLine(steps, index: 2) == "waiting: step 3 of 4: C")
        #expect(StepBar.plainLine(steps, index: 3) == "failed: step 4 of 4: D")
    }

    @Test func plainShowsAfter300msThenOneLinePerChange() {
        let (view, clock, out) = make(.plain)
        view.start()
        view.set(0, .active)
        clock.advance(milliseconds: 100)
        view.set(0, .done)
        view.set(1, .active)
        view.tick()
        #expect(out.text.isEmpty)
        clock.advance(milliseconds: 200)
        view.tick()
        view.tick()
        view.set(1, .done)
        view.set(2, .active)
        view.set(2, .failed)
        view.finish(.failure, "Sealing failed.")
        #expect(
            out.text == """
                step 2 of 3: Copy the disk...
                done: step 2 of 3: Copy the disk
                step 3 of 3: Seal...
                failed: step 3 of 3: Seal
                failed: Sealing failed.

                """)
        #expect(!out.text.contains(esc))
        #expect(!out.text.contains("\r"))
    }

    @Test func styledRedrawsTheBlockAndClearsItAtTheEnd() {
        let (view, clock, out) = make(TerminalStyle(styled: true, width: 80))
        view.start()
        view.set(0, .active)
        clock.advance(milliseconds: 300)
        view.tick()
        view.set(0, .done)
        view.finish(.success, "Image ready.")
        let wait = "\(esc)[2m·\(esc)[0m "
        #expect(
            out.writes == [
                "\r\(esc)[2K\(esc)[93m⠋\(esc)[0m Fetch the base\n"
                    + "\r\(esc)[2K\(wait)\(esc)[2mCopy the disk\(esc)[0m\n"
                    + "\r\(esc)[2K\(wait)\(esc)[2mSeal\(esc)[0m\n",
                "\(esc)[3A"
                    + "\r\(esc)[2K\(esc)[32m✓\(esc)[0m Fetch the base  \(esc)[32mdone\(esc)[0m\n"
                    + "\r\(esc)[2K\(wait)\(esc)[2mCopy the disk\(esc)[0m\n"
                    + "\r\(esc)[2K\(wait)\(esc)[2mSeal\(esc)[0m\n",
                "\(esc)[3A\r\(esc)[J\(esc)[32m✓\(esc)[0m Image ready.\n",
            ])
    }

    @Test func aQuickBarShowsOnlyTheResult() {
        let (view, _, out) = make(TerminalStyle(styled: true, width: 80))
        view.start()
        view.set(0, .active)
        view.set(0, .done)
        view.finish(.success, "Done.")
        #expect(out.writes == ["\(esc)[32m✓\(esc)[0m Done.\n"])
    }
}
