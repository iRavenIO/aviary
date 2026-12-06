import Darwin
import Foundation

/// How a choice menu ended.
enum ChoiceMenuResult: Equatable, Sendable {
    case picked(Int)
    case left
}

/// The keys of a choice menu as a pure state machine. The reader decides when a lone ESC is
/// final (a short read timeout), so the machine only sees whole key presses or the bytes of an
/// escape sequence one by one.
struct ChoiceMenuState: Equatable, Sendable {
    let count: Int
    private(set) var selected: Int
    private var pending: [UInt8] = []

    init(count: Int, selected: Int = 0) {
        self.count = max(count, 0)
        self.selected = count > 0 ? min(max(selected, 0), count - 1) : 0
    }

    /// Whether an escape sequence is half read.
    var inEscape: Bool { !pending.isEmpty }

    /// Feeds bytes; returns the end result as soon as one key ends the menu.
    mutating func feed(_ bytes: [UInt8]) -> ChoiceMenuResult? {
        for byte in bytes {
            if let result = feed(byte) { return result }
        }
        return nil
    }

    /// The reader calls this when ESC was followed by nothing within the timeout.
    mutating func escapeTimedOut() -> ChoiceMenuResult? {
        guard pending == [0x1B] else { return nil }
        pending = []
        return .left
    }

    private mutating func feed(_ byte: UInt8) -> ChoiceMenuResult? {
        switch pending.count {
        case 0:
            return key(byte)
        case 1:
            if byte == 0x5B || byte == 0x4F {  // ESC [ and ESC O
                pending.append(byte)
                return nil
            }
            pending = []
            return key(byte)  // ESC then another key: ESC starts afresh in `key`
        default:
            if byte >= 0x40 && byte <= 0x7E {  // the final byte of the sequence
                let plain = pending.count == 2
                pending = []
                if plain && byte == 0x41 { move(-1) }
                if plain && byte == 0x42 { move(1) }
            } else {
                pending.append(byte)  // a parameter byte: not an arrow
            }
            return nil
        }
    }

    private mutating func key(_ byte: UInt8) -> ChoiceMenuResult? {
        switch byte {
        case 0x1B:
            pending = [0x1B]
        case UInt8(ascii: "k"):
            move(-1)
        case UInt8(ascii: "j"):
            move(1)
        case 0x0D, 0x0A:
            return count > 0 ? .picked(selected) : .left
        case UInt8(ascii: "1")...UInt8(ascii: "9"):
            let index = Int(byte - UInt8(ascii: "1"))
            if index < count { return .picked(index) }
        case UInt8(ascii: "q"), 0x03, 0x04:
            return .left
        default:
            break
        }
        return nil
    }

    private mutating func move(_ step: Int) {
        guard count > 0 else { return }
        selected = (selected + step + count) % count
    }
}

/// Drawing of the menu and the live reader.
enum ChoiceMenu {
    static let hint = "Up and down to move, Enter to choose, Esc to leave."

    /// Whether colour may be used. The rule is `TerminalStyle`'s; the menu keeps none of its own.
    static func colourAllowed(_ environment: [String: String]) -> Bool {
        !TerminalStyle.plainRequested(environment)
    }

    /// The lines of the menu: one per title, then the hint. Titles are cleaned here.
    static func lines(titles: [String], selected: Int, colour: Bool) -> [String] {
        var out: [String] = []
        for (index, title) in titles.enumerated() {
            let text = ImageText.safe(title)
            if index == selected {
                out.append(colour ? "\u{1B}[7m> \(text)\u{1B}[0m" : "> \(text)")
            } else {
                out.append("  \(text)")
            }
        }
        out.append(hint)
        return out
    }

    /// The text that draws the lines, first time or over the earlier drawing.
    static func frame(_ lines: [String], redraw: Bool) -> String {
        var text = ""
        if redraw { text += "\u{1B}[\(lines.count)A" }
        for line in lines { text += "\r\u{1B}[2K" + line + "\r\n" }
        return text
    }

    /// The rows `line` takes on a terminal `columns` wide, counting wrapped rows. Colour
    /// sequences take no columns.
    static func rows(_ line: String, columns: Int) -> Int {
        let width = TextWidth.of(withoutColour(line))
        guard columns > 0, width > 0 else { return 1 }
        return (width + columns - 1) / columns
    }

    private static func withoutColour(_ text: String) -> String {
        text.replacingOccurrences(
            of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    /// The text that replaces the question, the menu and the hint with one line (C62): the
    /// question, two spaces and the choice, or "left" after Esc. The cursor stands below the
    /// hint when it is written. Without a question a choice leaves only its title and Esc
    /// leaves nothing.
    static func collapse(
        question: String?, lines: [String], result: ChoiceMenuResult, titles: [String],
        style: TerminalStyle, columns: Int
    ) -> String {
        let cleaned = question.map { SafeText.clean($0, keepNewlines: false) }
        var up = lines.reduce(0) { $0 + rows($1, columns: columns) }
        if let cleaned { up += rows(cleaned, columns: columns) }
        var text = "\r"
        if up > 0 { text += "\u{1B}[\(up)A" }
        text += "\u{1B}[J"
        let answer: String?
        switch result {
        case .picked(let index) where titles.indices.contains(index):
            answer = ImageText.safe(titles[index])
        case .picked:
            answer = nil
        case .left:
            answer = cleaned == nil ? nil : "left"
        }
        switch (cleaned, answer) {
        case (let question?, let answer?):
            text += style.title(question) + "  " + answer + "\r\n"
        case (let question?, nil):
            text += style.title(question) + "\r\n"
        case (nil, let answer?):
            text += answer + "\r\n"
        case (nil, nil):
            break
        }
        return text
    }

    /// Shows the menu with `terminal` and reads its keys. Returns nil when the terminal cannot
    /// be put in raw mode, so the caller can fall back to a typed prompt. The terminal is put
    /// back (raw mode off, cursor shown) on every path once it was entered: a choice, Esc,
    /// Ctrl-C, the end of the input and a thrown read error. Once the menu ends, it is
    /// replaced by one line with the question and the answer (`collapse`).
    static func run(
        titles: [String], style: TerminalStyle, terminal: any KeyTerminal,
        question: String? = nil, selected: Int = 0
    ) -> ChoiceMenuResult? {
        guard !titles.isEmpty else { return .left }
        guard terminal.enter() else { return nil }
        defer { terminal.restore() }
        if let question {
            let text = SafeText.clean(question, keepNewlines: false)
            terminal.write("\r" + style.title(text) + "\r\n")
        }
        var state = ChoiceMenuState(count: titles.count, selected: selected)
        var drawn = false
        var shown: [String] = []
        let finish = { (result: ChoiceMenuResult) -> ChoiceMenuResult in
            terminal.write(
                collapse(
                    question: question, lines: shown, result: result, titles: titles,
                    style: style, columns: terminal.columns))
            return result
        }
        do {
            while true {
                shown = lines(titles: titles, selected: state.selected, colour: style.styled)
                terminal.write(frame(shown, redraw: drawn))
                drawn = true
                guard let byte = try terminal.readByte(timeoutTenths: nil) else {
                    return finish(.left)
                }
                var result = state.feed([byte])
                while result == nil, state.inEscape {
                    // A lone ESC is told from an arrow by a short wait for the next byte.
                    if let next = try terminal.readByte(timeoutTenths: 1) {
                        result = state.feed([next])
                    } else {
                        result = state.escapeTimedOut()
                        break
                    }
                }
                if let result { return finish(result) }
            }
        } catch {
            return finish(.left)
        }
    }
}
