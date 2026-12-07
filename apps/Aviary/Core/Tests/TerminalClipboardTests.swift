import Foundation
import Testing

@testable import AviaryAppCore

/// Ruling L9: what an OSC 52 from the untrusted guest may do on the Mac's clipboard. A private
/// pasteboard and a test clock stand in; nothing touches the real general pasteboard.
@MainActor final class FakePasteboard: TerminalPasteboard {
    private(set) var writes: [String] = []
    var changeCount = 0
    /// False to test the one-write rule apart from the change count.
    var countsWrites = true
    func writePlainText(_ text: String) {
        writes.append(text)
        if countsWrites { changeCount += 1 }
    }
}

@MainActor final class TestClock {
    var now: TimeInterval = 1000
    var read: () -> TimeInterval { { MainActor.assumeIsolated { self.now } } }
}

private func osc52(_ text: String, selection: String = "c", st: Bool = false) -> String {
    "\u{1B}]52;\(selection);\(Data(text.utf8).base64EncodedString())" + (st ? "\u{1B}\\" : "\u{07}")
}

private func feed(_ guardian: inout TerminalOutputGuard, _ text: String) -> String {
    String(decoding: guardian.filter([UInt8](text.utf8)), as: UTF8.self)
}

@Suite struct TerminalClipboardGuardTests {
    @Test func belAndSTTerminatorsBothWork() {
        var g = TerminalOutputGuard()
        #expect(feed(&g, "x" + osc52("one") + "y") == "xy")
        #expect(g.takeClipboardText() == "one")
        #expect(feed(&g, "x" + osc52("two", st: true) + "y") == "xy")
        #expect(g.takeClipboardText() == "two")
        #expect(g.clipboardRefused == 0)
    }

    @Test func anySelectionGoesToTheOneClipboard() {
        var g = TerminalOutputGuard()
        for selection in ["", "p", "s0", "cpqs01234567"] {
            _ = feed(&g, osc52("t", selection: selection))
            #expect(g.takeClipboardText() == "t")
        }
    }

    @Test func theQueryIsRefusedAndNeverAnswered() {
        var g = TerminalOutputGuard()
        #expect(feed(&g, "a\u{1B}]52;c;?\u{07}b") == "ab")
        #expect(feed(&g, "a\u{1B}]52;p;?\u{1B}\\b") == "ab")
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 2)
    }

    @Test func invalidBase64IsRefused() {
        var g = TerminalOutputGuard()
        for body in ["!!!!", "aGVsbG8", "aGV sbG8=", "aGVs\nbG8="] {
            #expect(feed(&g, "\u{1B}]52;c;\(body)\u{07}") == "")
        }
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 4)
    }

    @Test func invalidUTF8IsRefused() {
        var g = TerminalOutputGuard()
        for bytes: [UInt8] in [[0xFF, 0xFE], [0x61, 0xC3], [0xED, 0xA0, 0x80]] {
            _ = feed(&g, "\u{1B}]52;c;\(Data(bytes).base64EncodedString())\u{07}")
        }
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 3)
    }

    @Test func anEmptySetIsRefusedSoTheClipboardIsNeverCleared() {
        var g = TerminalOutputGuard()
        _ = feed(&g, "\u{1B}]52;c;\u{07}")
        _ = feed(&g, osc52("\u{1B}\u{07}\u{01}"))
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 2)
    }

    @Test func exactlyTheLimitPassesAndOneByteMoreIsRefusedWhole() {
        var g = TerminalOutputGuard()
        let limit = TerminalClipboard.maxDecodedBytes
        _ = feed(&g, osc52(String(repeating: "a", count: limit)))
        #expect(g.takeClipboardText()?.utf8.count == limit)
        _ = feed(&g, osc52(String(repeating: "a", count: limit + 1)))
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 1)
    }

    @Test func controlCharactersAndEscapeSequencesAreStripped() {
        var g = TerminalOutputGuard()
        let evil =
            "a\tb\r\nc\u{1B}[31mred\u{1B}[0m\u{07}\u{00}\u{7F}\u{85}\u{9B}2Jd"
            + "\u{1B}]8;;https://evil.test\u{07}e\u{1B}]0;t\u{1B}\\f\u{1B}Pq\u{1B}\\g\u{1B}7h"
            + "\u{9D}0;x\u{9C}i\u{1B}"
        _ = feed(&g, osc52(evil))
        #expect(g.takeClipboardText() == "a\tb\r\ncreddefghi")
    }

    @Test func splitAcrossManySmallChunksStillWorks() {
        var g = TerminalOutputGuard()
        let bytes = [UInt8](("x" + osc52("split text") + "y").utf8)
        var out: [UInt8] = []
        for byte in bytes { out += g.filter([byte]) }
        #expect(String(decoding: out, as: UTF8.self) == "xy")
        #expect(g.takeClipboardText() == "split text")
        var h = TerminalOutputGuard()
        out = []
        var index = 0
        while index < bytes.count {
            let end = min(index + 3, bytes.count)
            out += h.filter(Array(bytes[index..<end]))
            index = end
        }
        #expect(String(decoding: out, as: UTF8.self) == "xy")
        #expect(h.takeClipboardText() == "split text")
    }

    /// Several MiB of an OSC 52 that never ends: the guard holds no more than its limit, nothing
    /// reaches the screen, and nothing is handed on.
    @Test func anUnendedHugeSetStaysBoundedAndWritesNothing() {
        var g = TerminalOutputGuard()
        #expect(g.filter([UInt8]("\u{1B}]52;c;".utf8)).isEmpty)
        let chunk = [UInt8](repeating: 0x41, count: 64 * 1024)
        var most = 0
        for _ in 0..<(6 * 16) {  // 6 MiB
            #expect(g.filter(chunk).isEmpty)
            most = max(most, g.heldClipboardBytes)
        }
        #expect(most <= TerminalClipboard.maxBodyBytes)
        #expect(g.heldClipboardBytes == 0)
        #expect(g.takeClipboardText() == nil)
        // Its end, when it comes, refuses it; the text after it shows again.
        #expect(feed(&g, "\u{07}after") == "after")
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 1)
    }

    @Test func cancelledByCANOrSUBIsRefused() {
        var g = TerminalOutputGuard()
        #expect(feed(&g, "\u{1B}]52;c;aGVsbG8=\u{18}ok") == "ok")
        #expect(feed(&g, "\u{1B}]52;c;aGVsbG8=\u{1A}ok") == "ok")
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 2)
    }

    @Test func otherOSCNumbersAreStillRemovedAndHandNothingOn() {
        var g = TerminalOutputGuard()
        #expect(
            feed(&g, "\u{1B}]5;c;aGVsbG8=\u{07}\u{1B}]520;c;aGVsbG8=\u{07}\u{1B}]152;c;aA==\u{07}z")
                == "z")
        #expect(g.takeClipboardText() == nil)
        #expect(g.removed == 3)
    }

    @Test func theSelectionParameterHasACap() {
        let ok = String(repeating: "c", count: TerminalClipboard.maxSelectionBytes)
        var g = TerminalOutputGuard()
        _ = feed(&g, osc52("x", selection: ok))
        #expect(g.takeClipboardText() == "x")
        _ = feed(&g, osc52("x", selection: ok + "c"))
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 1)
    }

    @Test func anEscapeThatIsNotSTCutsTheSetOff() {
        var g = TerminalOutputGuard()
        let out = feed(&g, "\u{1B}]52;c;eA==\u{1B}[1mok")
        #expect(g.takeClipboardText() == nil)
        #expect(g.clipboardRefused == 1)
        #expect(out == "\u{1B}[1mok")
    }

    @Test func onlyExactlyFiftyTwoIsTheClipboard() {
        var g = TerminalOutputGuard()
        let set = ";c;\(Data("x".utf8).base64EncodedString())\u{07}"
        #expect(feed(&g, "\u{1B}]052" + set + "a") == "a")
        #expect(feed(&g, "\u{1B}]5200" + set + "b") == "b")
        #expect(feed(&g, "\u{1B}]52525" + set + "c") == "c")
        #expect(g.takeClipboardText() == nil)
        #expect(g.removed == 3)
    }

    @Test func onlyTheNewestSetIsKept() {
        var g = TerminalOutputGuard()
        _ = feed(&g, osc52("first") + osc52("second"))
        #expect(g.takeClipboardText() == "second")
        #expect(g.takeClipboardText() == nil)
    }
}

@MainActor @Suite struct TerminalClipboardGateTests {
    private func gate() -> (TerminalClipboardGate, FakePasteboard, TestClock) {
        let board = FakePasteboard()
        let clock = TestClock()
        return (TerminalClipboardGate(pasteboard: board, clock: clock.read), board, clock)
    }

    @Test func noGestureIsRefused() {
        let (gate, board, _) = gate()
        #expect(!gate.offer("text"))
        #expect(board.writes.isEmpty)
        #expect(gate.refused == 1)
    }

    @Test func aGestureWithinTheWindowWrites() {
        let (gate, board, clock) = gate()
        gate.noteGesture()
        clock.now += TerminalClipboardGate.window
        #expect(gate.offer("text"))
        #expect(board.writes == ["text"])
        #expect(gate.written == 1)
    }

    /// Amendment C80: Claude Code's copy came up to about three seconds after the release.
    @Test func aCopyTwoAndAHalfSecondsAfterTheClickWrites() {
        let (gate, board, clock) = gate()
        gate.noteGesture()
        clock.now += 2.5
        #expect(gate.offer("text") && board.writes == ["text"])
    }

    @Test func eachRefusalNamesItsReason() {
        let (gate, board, clock) = gate()
        #expect(!gate.offer("text") && gate.lastRefusal == .noClick)
        gate.noteGesture()
        board.changeCount += 1
        #expect(!gate.offer("text") && gate.lastRefusal == .clipboardChanged)
        gate.noteGesture()
        #expect(!gate.offer("\u{1B}") && gate.lastRefusal == .badText)
        clock.now += TerminalClipboardGate.window + 0.001
        #expect(!gate.offer("text") && gate.lastRefusal == .tooLate)
    }

    @Test func aGestureOlderThanTheWindowIsRefused() {
        let (gate, board, clock) = gate()
        gate.noteGesture()
        clock.now += TerminalClipboardGate.window + 0.001
        #expect(!gate.offer("text"))
        clock.now += 60
        #expect(!gate.offer("text"))
        #expect(board.writes.isEmpty)
        #expect(gate.refused == 2)
    }

    @Test func aClockThatWentBackIsRefused() {
        let (gate, board, clock) = gate()
        gate.noteGesture()
        clock.now -= 0.5
        #expect(!gate.offer("text"))
        #expect(board.writes.isEmpty)
    }

    @Test func theGateCleansAndBoundsAgain() {
        let (gate, board, _) = gate()
        gate.noteGesture()
        #expect(gate.offer("a\u{1B}[2Jb\u{07}"))
        #expect(!gate.offer("\u{1B}\u{00}"))
        #expect(!gate.offer(String(repeating: "a", count: TerminalClipboard.maxDecodedBytes + 1)))
        #expect(board.writes == ["ab"])
        #expect(gate.refused == 2)
    }

    /// The whole path, as the view runs it: guest bytes, guard, gate, private pasteboard.
    @Test func guestBytesReachThePasteboardOnlyAfterAGesture() {
        let (gate, board, clock) = gate()
        var g = TerminalOutputGuard()
        _ = g.filter([UInt8](osc52("early").utf8))
        if let text = g.takeClipboardText() { gate.offer(text) }
        gate.noteGesture()
        clock.now += 0.2
        _ = g.filter([UInt8](osc52("copied").utf8))
        if let text = g.takeClipboardText() { gate.offer(text) }
        #expect(board.writes == ["copied"])
        #expect(gate.refused == 1)
    }
    @Test func oneGestureAllowsOneWriteOnly() {
        let (gate, board, clock) = gate()
        board.countsWrites = false
        gate.noteGesture()
        #expect(gate.offer("first"))
        clock.now += 0.1
        #expect(!gate.offer("second"))
        gate.noteGesture()
        #expect(gate.offer("third"))
        #expect(board.writes == ["first", "third"])
    }

    @Test func aClipboardChangedSinceTheGestureIsNotOverwritten() {
        let (gate, board, _) = gate()
        gate.noteGesture()
        board.changeCount += 1  // The person copied something after the click.
        #expect(!gate.offer("text"))
        #expect(board.writes.isEmpty)
    }

    @Test func onlyAClickThatWentToTheProgramOpensTheGate() {
        let opens = TerminalClipboardGate.opens
        #expect(opens(0, true, false, false))
        #expect(opens(2, true, false, false))
        #expect(!opens(1, true, false, false))  // Right button: the view's menu and Copy.
        #expect(!opens(0, false, false, false))  // No mouse reporting: the Mac's selection.
        #expect(!opens(0, true, true, false))  // Option-drag.
        #expect(!opens(0, true, false, true))  // Command-click.
    }

    @Test func aWriteShowsTheNoteWithTheCount() {
        let (gate, _, _) = gate()
        var counts: [Int] = []
        gate.onWrite = { counts.append($0) }
        gate.noteGesture()
        gate.offer("héllo")
        #expect(counts == [5])
        #expect(TerminalClipboardGate.note(characters: 5) == "The agent copied 5 characters")
        #expect(TerminalClipboardGate.note(characters: 1) == "The agent copied 1 character")
    }

    @Test func formatCharactersGoExceptTheJoiners() {
        let text = "a\u{202E}b\u{200B}c\u{200D}d\u{200C}e\u{FEFF}f\u{2066}g"
        #expect(TerminalClipboard.clean(text) == "abc\u{200D}d\u{200C}efg")
    }

    @Test func eightBitStringFormsAreRemovedWhole() {
        let text = "a\u{90}x\u{9C}b\u{98}y\u{9C}c\u{9E}z\u{9C}d\u{9F}w\u{9C}e\u{9D}v\u{07}f"
        #expect(TerminalClipboard.clean(text) == "abcdef")
    }
}
