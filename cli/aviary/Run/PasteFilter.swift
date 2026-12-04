/// Finds bracketed pastes in the person's input (ruling I4). Pure: no I/O, no clock.
///
/// A terminal sends a paste as `ESC [200~`, the text, `ESC [201~`. Bytes outside a paste pass at
/// once, and so does the start mark itself, so a key press is never delayed. The text of a paste
/// is held until its end mark comes, and then handed out as one `.paste` event; the caller sends
/// either that text or a replacement, followed by `pasteEnd`. A paste longer than
/// `maxHeldBytes` is passed as it is, and the rest of it too, up to its end mark. Marks may be
/// split over reads at any byte. A start mark inside a paste is text of the paste.
struct PasteFilter: Sendable, Equatable {
    static let pasteStart = DetachKeyScanner.pasteStart
    static let pasteEnd = DetachKeyScanner.pasteEnd
    /// The most text a paste may have and still be looked at: 64 KB.
    static let maxHeldBytes = 64 * 1024

    enum Event: Sendable, Equatable {
        /// Send these bytes as they are.
        case pass([UInt8])
        /// The text of a whole paste, without its marks. Its start mark was already passed; the
        /// caller sends this text, or what replaces it, and then `pasteEnd`.
        case paste([UInt8])

        var isPaste: Bool {
            if case .paste = self { true } else { false }
        }
    }

    private enum State: Sendable, Equatable {
        case outside
        /// Inside a paste whose text is held.
        case holding
        /// Inside a paste that is passed through as it is (too long, or its end came too late).
        case passing
    }

    private var state = State.outside
    /// The text held so far, the bytes of a partial end mark at its end included.
    private var held: [UInt8] = []
    /// How many bytes of the mark looked for (start outside, end inside) matched last.
    private var matched = 0

    /// True while the text of a paste is held.
    var isHolding: Bool { state == .holding }

    /// Takes the next read and gives what to send, in order.
    mutating func feed(_ bytes: [UInt8]) -> [Event] {
        var events: [Event] = []
        var run: [UInt8] = []
        for byte in bytes {
            switch state {
            case .outside:
                run.append(byte)
                if step(byte, Self.pasteStart) {
                    state = .holding
                    held = []
                }
            case .passing:
                run.append(byte)
                if step(byte, Self.pasteEnd) { state = .outside }
            case .holding:
                held.append(byte)
                if step(byte, Self.pasteEnd) {
                    if !run.isEmpty { events.append(.pass(run)) }
                    run = []
                    events.append(.paste(Array(held.dropLast(Self.pasteEnd.count))))
                    held = []
                    state = .outside
                } else if held.count - matched > Self.maxHeldBytes {
                    // Too long to be a list of paths: passed as it is. `matched` goes on, so an
                    // end mark that began inside the held text still ends the paste.
                    run += held
                    held = []
                    state = .passing
                }
            }
        }
        if !run.isEmpty { events.append(.pass(run)) }
        return events
    }

    /// Gives up the held text: its end did not come in time. The rest of the paste passes as it
    /// is. Empty when nothing is held.
    mutating func giveUp() -> [UInt8] {
        guard state == .holding else { return [] }
        state = .passing
        defer { held = [] }
        return held
    }

    /// Follows a mark over one byte; true when the mark is complete.
    private mutating func step(_ byte: UInt8, _ mark: [UInt8]) -> Bool {
        if byte == mark[matched] {
            matched += 1
            if matched == mark.count {
                matched = 0
                return true
            }
        } else {
            // ESC appears only first in a mark, so a mismatch restarts at ESC or at nothing.
            matched = byte == 0x1B ? 1 : 0
        }
        return false
    }
}

/// Reads the text of a paste as a list of file paths, as Terminal and iTerm write a dropped file
/// (ruling I4). Pure: no I/O; `home` is given.
enum PastePaths {
    /// The most paths one paste may name (the most files one import takes).
    static let maxPaths = 20

    /// The paths, or nil when the text is anything but 1 to 20 paths. Paths are separated by
    /// spaces or line ends. A path is written plainly with a backslash before a space or a
    /// special character, or in single or double quotes. Each must be absolute or begin with
    /// `~/`. No control character is allowed anywhere, inside quotes neither. Variables, globs,
    /// command substitution and `~user` are never expanded: text that would need them is not a
    /// list of paths.
    static func parse(_ bytes: [UInt8], home: String) -> [String]? {
        guard let text = String(validating: bytes, as: UTF8.self) else { return nil }
        let scalars = Array(text.unicodeScalars)
        var paths: [String] = []
        var index = 0
        while true {
            while index < scalars.count, isSeparator(scalars[index]) { index += 1 }
            if index == scalars.count { break }
            guard let path = word(scalars, &index, home: home) else { return nil }
            paths.append(path)
            if paths.count > maxPaths { return nil }
        }
        return paths.isEmpty ? nil : paths
    }

    private static func isSeparator(_ c: Unicode.Scalar) -> Bool {
        c == " " || c == "\n" || c == "\r"
    }

    /// C0, DEL and C1 controls.
    static func isControl(_ c: Unicode.Scalar) -> Bool {
        c.value < 0x20 || (c.value >= 0x7F && c.value < 0xA0)
    }

    /// Characters that a shell would treat specially when they stand unquoted. A terminal quotes
    /// them in a path it writes; one that stands bare means the text is not a plain path.
    private static let unquotedSpecial: Set<Unicode.Scalar> = [
        "$", "`", "*", "?", "[", "]", "{", "}", ";", "&", "|", "<", ">", "(", ")", "!",
    ]

    /// Reads one word from `index` up to a separator. Nil when it is not a path.
    private static func word(_ s: [Unicode.Scalar], _ index: inout Int, home: String) -> String? {
        var out = ""
        // A leading `~/` (unquoted) is the person's home; any other `~` at the start is refused.
        if s[index] == "~" {
            guard index + 1 < s.count, s[index + 1] == "/" else { return nil }
            out = home.hasSuffix("/") ? String(home.dropLast()) : home
            index += 1
        }
        while index < s.count, !isSeparator(s[index]) {
            let c = s[index]
            if isControl(c) { return nil }
            switch c {
            case "\\":
                index += 1
                guard index < s.count, !isControl(s[index]) else { return nil }
                out.unicodeScalars.append(s[index])
                index += 1
            case "'":
                index += 1
                while true {
                    guard index < s.count, !isControl(s[index]) else { return nil }
                    if s[index] == "'" { break }
                    out.unicodeScalars.append(s[index])
                    index += 1
                }
                index += 1
            case "\"":
                index += 1
                while true {
                    guard index < s.count, !isControl(s[index]) else { return nil }
                    let q = s[index]
                    if q == "\"" { break }
                    if q == "$" || q == "`" { return nil }
                    if q == "\\", index + 1 < s.count,
                        ["\"", "\\", "$", "`"].contains(s[index + 1])
                    {
                        index += 1
                    }
                    guard !isControl(s[index]) else { return nil }
                    out.unicodeScalars.append(s[index])
                    index += 1
                }
                index += 1
            default:
                if unquotedSpecial.contains(c) { return nil }
                out.unicodeScalars.append(c)
                index += 1
            }
        }
        guard out.hasPrefix("/") else { return nil }
        return out
    }

    /// True when `path` is `folder` or lies inside it, by the text of both after `.` and `..`
    /// are taken out. `/a/proj-2` is not inside `/a/proj`.
    static func isInside(_ path: String, folder: String) -> Bool {
        let p = components(path)
        let f = components(folder)
        guard !folder.isEmpty, folder.hasPrefix("/"), p.count >= f.count else { return false }
        return Array(p[0..<f.count]) == f
    }

    /// The parts of an absolute path, with `.` and `..` resolved by text only.
    static func components(_ path: String) -> [String] {
        var out: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !out.isEmpty { out.removeLast() }
                continue
            }
            out.append(String(part))
        }
        return out
    }

    /// The path as one shell word: unchanged when it has only plain characters, else in single
    /// quotes with each single quote written as `'\''`.
    static func quoted(_ path: String) -> String {
        let plain = path.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
                || "/._-+,:@%=".unicodeScalars.contains($0)
        }
        if plain && !path.isEmpty { return path }
        var out = "'"
        for c in path.unicodeScalars {
            if c == "'" { out += "'\\''" } else { out.unicodeScalars.append(c) }
        }
        return out + "'"
    }
}
