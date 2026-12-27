import AviaryKit
import Foundation

/// Mac key events to the fields of a CDP `Input.dispatchKeyEvent`.
/// No AppKit here: the view passes the key code, the typed characters and the modifier flags.
public enum BrowserKeyMap {
    /// The CDP modifier bits.
    public static let alt = 1
    public static let control = 2
    public static let meta = 4
    public static let shift = 8

    /// What the view reads from a Mac key event.
    public struct Press: Equatable, Sendable {
        public var macKeyCode: UInt16
        /// The characters the key makes with the modifiers held (`characters` of the event).
        public var characters: String
        public var shift = false
        public var option = false
        public var control = false
        public var command = false

        public init(
            macKeyCode: UInt16, characters: String, shift: Bool = false, option: Bool = false,
            control: Bool = false, command: Bool = false
        ) {
            self.macKeyCode = macKeyCode
            self.characters = characters
            self.shift = shift
            self.option = option
            self.control = control
            self.command = command
        }

        public var modifiers: Int {
            (option ? BrowserKeyMap.alt : 0) | (control ? BrowserKeyMap.control : 0)
                | (command ? BrowserKeyMap.meta : 0) | (shift ? BrowserKeyMap.shift : 0)
        }
    }

    /// One key: its CDP `key`, `code` and the Windows virtual key code.
    struct Entry {
        let key: String
        let code: String
        let vk: Int
        /// The text a press makes without modifiers; empty for keys that make none.
        let text: String
    }

    /// The rows of a key press or release; empty for a key the page does not get (Command
    /// combinations belong to the Mac, and a key with no known code).
    public static func rows(target: String, press: Press, down: Bool) -> [BrowserInputRow] {
        guard !press.command, let entry = entry(for: press) else { return [] }
        var row = BrowserInputRow(target: target, kind: .key)
        row.key = entry.key
        row.code = entry.code
        row.keyCode = entry.vk
        row.modifiers = press.modifiers
        if !down {
            row.event = "keyUp"
            return [row]
        }
        // Text only when the key makes a character and no Control or Alt turns it into a command.
        let text = (press.control || press.option) ? "" : entry.text
        row.event = text.isEmpty ? "rawKeyDown" : "keyDown"
        row.text = text
        return [row]
    }

    static func entry(for press: Press) -> Entry? {
        if let named = named[press.macKeyCode] { return named }
        guard let base = printable[press.macKeyCode] else { return nil }
        // The character the Mac made, when it is one character that fits; else the plain one.
        let typed = press.characters
        let made =
            typed.count == 1 && typed.utf8.count <= BrowserLimits.keyTextBytes
            && !(typed.unicodeScalars.first.map { $0.value < 0x20 || $0.value == 0x7F } ?? true)
        let text = made ? typed : (press.shift ? base.shifted : base.plain)
        let key = made ? typed : text
        return Entry(key: key, code: base.code, vk: base.vk, text: text)
    }

    struct Printable {
        let code: String
        let vk: Int
        let plain: String
        let shifted: String
    }

    private static func letter(_ c: String) -> Printable {
        Printable(
            code: "Key" + c.uppercased(), vk: Int(c.uppercased().unicodeScalars.first!.value),
            plain: c, shifted: c.uppercased())
    }

    private static func digit(_ d: String, _ shifted: String) -> Printable {
        Printable(
            code: "Digit" + d, vk: Int(d.unicodeScalars.first!.value), plain: d, shifted: shifted)
    }

    static let printable: [UInt16: Printable] = [
        0: letter("a"), 1: letter("s"), 2: letter("d"), 3: letter("f"), 4: letter("h"),
        5: letter("g"), 6: letter("z"), 7: letter("x"), 8: letter("c"), 9: letter("v"),
        11: letter("b"), 12: letter("q"), 13: letter("w"), 14: letter("e"), 15: letter("r"),
        16: letter("y"), 17: letter("t"), 31: letter("o"), 32: letter("u"), 34: letter("i"),
        35: letter("p"), 37: letter("l"), 38: letter("j"), 40: letter("k"), 45: letter("n"),
        46: letter("m"),
        18: digit("1", "!"), 19: digit("2", "@"), 20: digit("3", "#"), 21: digit("4", "$"),
        23: digit("5", "%"), 22: digit("6", "^"), 26: digit("7", "&"), 28: digit("8", "*"),
        25: digit("9", "("), 29: digit("0", ")"),
        24: Printable(code: "Equal", vk: 187, plain: "=", shifted: "+"),
        27: Printable(code: "Minus", vk: 189, plain: "-", shifted: "_"),
        30: Printable(code: "BracketRight", vk: 221, plain: "]", shifted: "}"),
        33: Printable(code: "BracketLeft", vk: 219, plain: "[", shifted: "{"),
        39: Printable(code: "Quote", vk: 222, plain: "'", shifted: "\""),
        41: Printable(code: "Semicolon", vk: 186, plain: ";", shifted: ":"),
        42: Printable(code: "Backslash", vk: 220, plain: "\\", shifted: "|"),
        43: Printable(code: "Comma", vk: 188, plain: ",", shifted: "<"),
        44: Printable(code: "Slash", vk: 191, plain: "/", shifted: "?"),
        47: Printable(code: "Period", vk: 190, plain: ".", shifted: ">"),
        50: Printable(code: "Backquote", vk: 192, plain: "`", shifted: "~"),
        49: Printable(code: "Space", vk: 32, plain: " ", shifted: " "),
    ]

    static let named: [UInt16: Entry] = [
        36: Entry(key: "Enter", code: "Enter", vk: 13, text: "\r"),
        76: Entry(key: "Enter", code: "NumpadEnter", vk: 13, text: "\r"),
        48: Entry(key: "Tab", code: "Tab", vk: 9, text: ""),
        51: Entry(key: "Backspace", code: "Backspace", vk: 8, text: ""),
        53: Entry(key: "Escape", code: "Escape", vk: 27, text: ""),
        117: Entry(key: "Delete", code: "Delete", vk: 46, text: ""),
        115: Entry(key: "Home", code: "Home", vk: 36, text: ""),
        119: Entry(key: "End", code: "End", vk: 35, text: ""),
        116: Entry(key: "PageUp", code: "PageUp", vk: 33, text: ""),
        121: Entry(key: "PageDown", code: "PageDown", vk: 34, text: ""),
        123: Entry(key: "ArrowLeft", code: "ArrowLeft", vk: 37, text: ""),
        126: Entry(key: "ArrowUp", code: "ArrowUp", vk: 38, text: ""),
        124: Entry(key: "ArrowRight", code: "ArrowRight", vk: 39, text: ""),
        125: Entry(key: "ArrowDown", code: "ArrowDown", vk: 40, text: ""),
        122: Entry(key: "F1", code: "F1", vk: 112, text: ""),
        120: Entry(key: "F2", code: "F2", vk: 113, text: ""),
        99: Entry(key: "F3", code: "F3", vk: 114, text: ""),
        118: Entry(key: "F4", code: "F4", vk: 115, text: ""),
        96: Entry(key: "F5", code: "F5", vk: 116, text: ""),
        97: Entry(key: "F6", code: "F6", vk: 117, text: ""),
        98: Entry(key: "F7", code: "F7", vk: 118, text: ""),
        100: Entry(key: "F8", code: "F8", vk: 119, text: ""),
        101: Entry(key: "F9", code: "F9", vk: 120, text: ""),
        109: Entry(key: "F10", code: "F10", vk: 121, text: ""),
        103: Entry(key: "F11", code: "F11", vk: 122, text: ""),
        111: Entry(key: "F12", code: "F12", vk: 123, text: ""),
    ]
}
