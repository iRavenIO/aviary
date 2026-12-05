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

    /// Whether colour may be used: not with `NO_COLOR` set (to anything non-empty) and not on a
    /// dumb terminal.
    static func colourAllowed(_ environment: [String: String]) -> Bool {
        if let no = environment["NO_COLOR"], !no.isEmpty { return false }
        let term = environment["TERM"] ?? ""
        return !term.isEmpty && term != "dumb"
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

    /// Shows the menu on standard error and reads keys from descriptor 0. Returns nil when the
    /// terminal cannot be put in raw mode, so the caller can fall back to a typed prompt.
    static func run(titles: [String], environment: [String: String]) -> ChoiceMenuResult? {
        guard !titles.isEmpty else { return .left }
        var saved = termios()
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else { return nil }
        var raw = saved
        cfmakeraw(&raw)
        raw.c_cc.16 = 1  // VMIN (index 16 on macOS)
        raw.c_cc.17 = 0  // VTIME (index 17 on macOS)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return nil }
        defer { tcsetattr(STDIN_FILENO, TCSANOW, &saved) }
        let colour = colourAllowed(environment)
        write("\u{1B}[?25l")
        defer { write("\u{1B}[?25h") }
        var state = ChoiceMenuState(count: titles.count)
        var drawn = false
        while true {
            write(
                frame(
                    lines(titles: titles, selected: state.selected, colour: colour),
                    redraw: drawn))
            drawn = true
            guard let byte = readByte(timeoutTenths: nil) else { return .left }
            var result = state.feed([byte])
            while result == nil, state.inEscape {
                // A lone ESC is told from an arrow by a short wait for the next byte.
                if let next = readByte(timeoutTenths: 1) {
                    result = state.feed([next])
                } else {
                    result = state.escapeTimedOut()
                    break
                }
            }
            if let result { return result }
        }
    }

    /// One byte from descriptor 0. With a timeout, nil means nothing came; without one, nil
    /// means the input ended or failed.
    private static func readByte(timeoutTenths: UInt8?) -> UInt8? {
        var settings = termios()
        if let timeoutTenths, tcgetattr(STDIN_FILENO, &settings) == 0 {
            var timed = settings
            timed.c_cc.16 = 0
            timed.c_cc.17 = timeoutTenths
            tcsetattr(STDIN_FILENO, TCSANOW, &timed)
            defer { tcsetattr(STDIN_FILENO, TCSANOW, &settings) }
            return readOne()
        }
        while true {
            var byte: UInt8 = 0
            let count = read(STDIN_FILENO, &byte, 1)
            if count == 1 { return byte }
            if count < 0 && errno == EINTR { continue }
            return nil
        }
    }

    private static func readOne() -> UInt8? {
        var byte: UInt8 = 0
        return read(STDIN_FILENO, &byte, 1) == 1 ? byte : nil
    }

    private static func write(_ text: String) {
        let bytes = Array(text.utf8)
        var done = 0
        while done < bytes.count {
            let count = bytes[done...].withUnsafeBytes {
                Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count)
            }
            if count <= 0 { return }
            done += count
        }
    }
}
