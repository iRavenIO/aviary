import AviaryKit
import Foundation
import Testing

@testable import aviary

@Suite struct ChoiceMenuStateTests {
    private let up: [UInt8] = [0x1B, 0x5B, 0x41]
    private let down: [UInt8] = [0x1B, 0x5B, 0x42]

    @Test func arrowsMoveAndWrap() {
        var state = ChoiceMenuState(count: 3)
        #expect(state.feed(down) == nil)
        #expect(state.selected == 1)
        #expect(state.feed([0x1B, 0x4F, 0x42]) == nil)
        #expect(state.selected == 2)
        #expect(state.feed(down) == nil)
        #expect(state.selected == 0)
        #expect(state.feed(up) == nil)
        #expect(state.selected == 2)
        #expect(state.feed([UInt8(ascii: "k")]) == nil)
        #expect(state.selected == 1)
        #expect(state.feed([UInt8(ascii: "j")]) == nil)
        #expect(state.selected == 2)
    }

    @Test func enterPicksTheHighlightedRow() {
        var state = ChoiceMenuState(count: 3)
        _ = state.feed(down)
        #expect(state.feed([0x0D]) == .picked(1))
        var other = ChoiceMenuState(count: 3)
        #expect(other.feed([0x0A]) == .picked(0))
    }

    @Test func digitsPickAtOnceWhenInRange() {
        var state = ChoiceMenuState(count: 3)
        #expect(state.feed([UInt8(ascii: "3")]) == .picked(2))
        #expect(state.feed([UInt8(ascii: "4")]) == nil)
        #expect(state.feed([UInt8(ascii: "0")]) == nil)
        #expect(state.feed([UInt8(ascii: "9")]) == nil)
        #expect(state.selected == 0)
    }

    @Test func eachWayOfLeaving() {
        for byte: UInt8 in [UInt8(ascii: "q"), 0x03, 0x04] {
            var state = ChoiceMenuState(count: 2)
            #expect(state.feed([byte]) == .left)
        }
        var lone = ChoiceMenuState(count: 2)
        #expect(lone.feed([0x1B]) == nil)
        #expect(lone.inEscape)
        #expect(lone.escapeTimedOut() == .left)
    }

    @Test func aSplitSequenceFedByteByByte() {
        var state = ChoiceMenuState(count: 3)
        #expect(state.feed([0x1B]) == nil)
        #expect(state.feed([0x5B]) == nil)
        #expect(state.inEscape)
        #expect(state.feed([0x42]) == nil)
        #expect(!state.inEscape)
        #expect(state.selected == 1)
        // A timeout between the bytes of a sequence does nothing once `[` has come.
        _ = state.feed([0x1B, 0x5B])
        #expect(state.escapeTimedOut() == nil)
    }

    @Test func otherSequencesAreIgnored() {
        var state = ChoiceMenuState(count: 3)
        // Right arrow, and a sequence with parameters whose digits must not pick a row.
        #expect(state.feed([0x1B, 0x5B, 0x43]) == nil)
        #expect(state.feed([0x1B, 0x5B, 0x31, 0x3B, 0x35, 0x41]) == nil)
        #expect(state.selected == 0)
        #expect(!state.inEscape)
    }
}

@Suite struct ChoiceMenuDrawingTests {
    @Test func plainRows() {
        let lines = ChoiceMenu.lines(titles: ["One", "Two"], selected: 1, colour: false)
        #expect(lines == ["  One", "> Two", ChoiceMenu.hint])
        #expect(ChoiceMenu.hint == "Up and down to move, Enter to choose, Esc to leave.")
    }

    @Test func colourOnlyOnTheSelectedRow() {
        let lines = ChoiceMenu.lines(titles: ["One", "Two"], selected: 0, colour: true)
        #expect(lines[0] == "\u{1B}[7m> One\u{1B}[0m")
        #expect(lines[1] == "  Two")
    }

    @Test func colourRespectsNoColorAndDumb() {
        #expect(ChoiceMenu.colourAllowed(["TERM": "xterm"]))
        #expect(!ChoiceMenu.colourAllowed(["TERM": "xterm", "NO_COLOR": "1"]))
        #expect(!ChoiceMenu.colourAllowed(["TERM": "dumb"]))
        #expect(!ChoiceMenu.colourAllowed([:]))
    }

    @Test func aTitleWithAnEscapeIsCleaned() {
        let lines = ChoiceMenu.lines(titles: ["a\u{1B}[31mb"], selected: 0, colour: false)
        #expect(!lines[0].contains("\u{1B}"))
        #expect(lines[0].hasPrefix("> a"))
    }

    @Test func redrawMovesUpOverTheEarlierLines() {
        let lines = ["x", "y"]
        #expect(!ChoiceMenu.frame(lines, redraw: false).contains("\u{1B}[2A"))
        #expect(ChoiceMenu.frame(lines, redraw: true).hasPrefix("\u{1B}[2A"))
    }
}

/// A keyboard of a set width that records what was drawn.
final class NarrowKeys: KeyTerminal, @unchecked Sendable {
    private var bytes: [UInt8]
    let columns: Int
    private let opens: Bool
    private(set) var drawn = ""

    init(_ bytes: [UInt8], columns: Int = 80, opens: Bool = true) {
        self.bytes = bytes
        self.columns = columns
        self.opens = opens
    }

    func enter(fullScreen: Bool) -> Bool { opens }
    func readByte(timeoutTenths: UInt8?) throws -> UInt8? {
        bytes.isEmpty ? nil : bytes.removeFirst()
    }
    func write(_ text: String) { drawn += text }
    func restore() {}
}

@Suite struct ChoiceMenuCollapseTests {
    private let esc = "\u{1B}"

    /// The text written after the last drawing of the menu.
    private func tail(_ drawn: String) -> String {
        let hint = ChoiceMenu.hint + "\r\n"
        guard let range = drawn.range(of: hint, options: .backwards) else { return drawn }
        return String(drawn[range.upperBound...])
    }

    @Test func aPickLeavesTheQuestionAndTheChoice() {
        let keys = NarrowKeys([0x1B, 0x5B, 0x42, 0x0D])
        let result = ChoiceMenu.run(
            titles: ["One", "Two"], style: .plain, terminal: keys, question: "Which one?")
        #expect(result == .picked(1))
        // The question, two rows and the hint: four rows up, erased, one line written.
        #expect(tail(keys.drawn) == "\r\(esc)[4A\(esc)[JWhich one?  Two\r\n")
    }

    @Test func escLeavesTheQuestionAndLeft() {
        let keys = NarrowKeys([0x1B])
        let result = ChoiceMenu.run(
            titles: ["One", "Two"], style: .plain, terminal: keys, question: "Which one?")
        #expect(result == .left)
        #expect(tail(keys.drawn) == "\r\(esc)[4A\(esc)[JWhich one?  left\r\n")
    }

    @Test func wrappedRowsAreCountedAtTheTerminalWidth() {
        // At 20 columns: the question takes 2 rows, "> " plus a 30 column title 2, "  B" 1,
        // and the 51 column hint 3: eight rows.
        let title = String(repeating: "x", count: 30)
        let keys = NarrowKeys([0x0D], columns: 20)
        let result = ChoiceMenu.run(
            titles: [title, "B"], style: .plain, terminal: keys,
            question: "A question that is long")
        #expect(result == .picked(0))
        let want = "\r\(esc)[8A\(esc)[J" + "A question that is long  \(title)\r\n"
        #expect(tail(keys.drawn) == want)
    }

    @Test func colourTakesNoColumns() {
        #expect(ChoiceMenu.rows("\(esc)[7m> abc\(esc)[0m", columns: 5) == 1)
        #expect(ChoiceMenu.rows("", columns: 5) == 1)
        #expect(ChoiceMenu.rows("abcdef", columns: 5) == 2)
        #expect(ChoiceMenu.rows("abcde", columns: 5) == 1)
        #expect(ChoiceMenu.rows("\u{4E2D}\u{6587}\u{4E2D}", columns: 5) == 2)
    }

    @Test func withoutAQuestionAPickLeavesOnlyTheChoice() {
        let keys = NarrowKeys([0x0D])
        let picked = ChoiceMenu.run(titles: ["One", "Two"], style: .plain, terminal: keys)
        #expect(picked == .picked(0))
        #expect(tail(keys.drawn) == "\r\(esc)[3A\(esc)[JOne\r\n")
        let left = NarrowKeys([0x03])
        #expect(ChoiceMenu.run(titles: ["One"], style: .plain, terminal: left) == .left)
        #expect(tail(left.drawn) == "\r\(esc)[2A\(esc)[J")
    }

    @Test func noFormWritesNothing() {
        let keys = NarrowKeys([0x0D], opens: false)
        #expect(
            ChoiceMenu.run(titles: ["One"], style: .plain, terminal: keys, question: "Q?") == nil)
        #expect(keys.drawn.isEmpty)
    }
}

@Suite(.serialized) struct SignInMenuTests {
    private func makeWorld() throws -> RunWorld {
        let world = try RunWorld()
        world.setWays(
            [SignInCommandTests.apiKey, SignInCommandTests.oauth, SignInCommandTests.other],
            current: "api-key")
        return world
    }

    @Test func aPickedRowStoresThatWay() async throws {
        let world = try makeWorld()
        let rows = Rows()
        let status = try await world.signIn(
            [], input: .success(SignInCommandTests.secret), menu: .picked(2), rows: rows)
        #expect(status == 0)
        #expect(
            world.daemon.credentials.withLock { $0.sets.first?.request.slot } == "anthropic-third")
        let shown = try #require(rows.lists.withLock { $0.first })
        #expect(shown.count == 3)
        #expect(shown[0] == "API key (stored in the old slot anthropic), default")
        #expect(shown[1] == "Subscription (not stored)")
        #expect(!world.stderr.contains("Which way"))
    }

    @Test func leavingStoresNothing() async throws {
        let world = try makeWorld()
        let status = try await world.signIn([], menu: .left)
        #expect(status == 64)
        #expect(world.stderr.contains("no way was chosen; nothing was stored."))
        #expect(world.daemon.credentials.withLock { $0.sets.isEmpty })
    }

    @Test func notAtATerminalNeverShowsTheMenu() async throws {
        let world = try makeWorld()
        let rows = Rows()
        let status = try await world.signIn([], atTerminal: false, menu: .picked(0), rows: rows)
        #expect(status == 0)
        #expect(rows.lists.withLock { $0.isEmpty })
        #expect(world.stdout.contains("Subscription"))
    }
}
