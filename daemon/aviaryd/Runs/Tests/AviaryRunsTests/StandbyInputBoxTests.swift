import AviaryKit
import Testing

@testable import AviaryRuns

// Owner's run, 7 December 2026: a text selection in the agent's terminal sends mouse reports,
// and they marked the input box as holding unsent text, so the live permission change was
// refused until the next Enter. Escape-only input leaves the box as it was.

@Suite struct StandbyInputBoxTests {
    private func data(_ text: String) -> TerminalFrame { .data(Array(text.utf8)) }

    @Test func escapeOnlyInputDoesNotChangeTheBox() {
        let frames = [
            "\u{1B}[<0;12;5M", "\u{1B}[<32;20;5M\u{1B}[<0;20;5m",  // click, drag, release
            "\u{1B}[I", "\u{1B}[O",  // focus in and out
            "\u{1B}[A", "\u{1B}OB",  // arrows, normal and application mode
            "\u{1B}[<64;10;10M",  // wheel
            "\u{1B}[2~", "\u{1B}[24~",  // Insert, F12
            "\u{1B}[", "\u{1B}",  // cut short
        ]
        for frame in frames {
            #expect(!StandbyTerminalGate.changesInputBox(data(frame)), "\(frame.debugDescription)")
        }
    }

    @Test func textChangesTheBox() {
        let frames = [
            "a", "hello", "\u{7F}", "\u{1B}[Ax", "\u{1B}b",  // text, backspace, mixed, Option-b
            "\u{1B}[200~pasted\u{1B}[201~",
        ]
        for frame in frames {
            #expect(StandbyTerminalGate.changesInputBox(data(frame)), "\(frame.debugDescription)")
        }
        #expect(StandbyTerminalGate.changesInputBox(.endOfInput))
        #expect(StandbyTerminalGate.changesInputBox(.signal(.int)))
    }
}
