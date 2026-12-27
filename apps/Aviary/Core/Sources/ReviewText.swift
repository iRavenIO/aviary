import AviaryKit
import Foundation

/// Text that came from the guest, made safe to show.
public enum ReviewText {
    /// Hidden characters become visible markers. A tab stays, because a diff line needs it.
    public static func safe(_ text: String) -> String {
        // A real backslash is doubled, so a marker can never be the text's own.
        marked(text.replacingOccurrences(of: "\\", with: "\\\\"))
    }

    /// The same for a text whose backslashes are doubled already, such as the daemon's display
    /// form of a path. The daemon marks the characters of H15; this also marks the others that
    /// draw nothing, look like a space or break a line.
    public static func marked(_ text: String) -> String {
        guard
            text.unicodeScalars.contains(where: { !$0.isASCII || $0.value < 0x20 || $0 == "\u{7F}" }
            )
        else { return text }
        var out = String.UnicodeScalarView()
        var before: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if scalar != "\t", isHidden(scalar), !isEmojiForm(scalar, after: before) {
                let code = String(scalar.value, radix: 16, uppercase: true)
                out.append(contentsOf: "\\u{\(code)}".unicodeScalars)
            } else {
                out.append(scalar)
            }
            before = scalar
        }
        return String(out)
    }

    /// A character that draws nothing, or draws the same as a plain space.
    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        if ChangePathDisplay.isHidden(scalar) || scalar.properties.isDefaultIgnorableCodePoint {
            return true
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
            return true
        case .spaceSeparator: return scalar != " "
        // The empty pattern of Braille is a letter that draws nothing.
        default: return scalar.value == 0x2800
        }
    }

    /// The mark that asks for the coloured form of the emoji before it: a common, harmless pair.
    private static func isEmojiForm(_ scalar: Unicode.Scalar, after: Unicode.Scalar?) -> Bool {
        guard scalar.value == 0xFE0F, let after else { return false }
        return after.properties.isEmoji
    }

    /// The same text with its parts in the order they are stored. Letters that are written from
    /// right to left turn the numbers and signs beside them round, so `x = 1 + 2` could be shown
    /// as `2 + 1 = x`. Each run of such letters gets a place of its own: its words read as they
    /// should, and everything around it stays in order. Only for a text that is marked already.
    public static func inOrder(_ marked: String) -> String {
        guard marked.unicodeScalars.contains(where: isRightToLeft) else { return marked }
        var out = String.UnicodeScalarView()
        // The first strong character sets the direction of the whole line: from left to right.
        out.append("\u{200E}")
        var spaces = String.UnicodeScalarView()
        var inside = false
        for scalar in marked.unicodeScalars {
            if isRightToLeft(scalar) {
                if !inside { out.append("\u{2067}") }
                inside = true
                out.append(contentsOf: spaces)
                spaces.removeAll()
                out.append(scalar)
            } else if inside, scalar == " " {
                // It belongs to the run only when more such letters follow.
                spaces.append(scalar)
            } else {
                if inside { out.append("\u{2069}") }
                inside = false
                out.append(contentsOf: spaces)
                spaces.removeAll()
                out.append(scalar)
            }
        }
        if inside { out.append("\u{2069}") }
        out.append(contentsOf: spaces)
        return String(out)
    }

    /// The blocks of Unicode that are written from right to left.
    static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x10800...0x10FFF,
            0x1E800...0x1EFFF:
            true
        default: false
        }
    }

    /// A display name on its own: marked, and in the order it is stored.
    public static func name(_ display: String) -> String { inOrder(marked(display)) }

    /// A display name inside a sentence of the app: in quotation marks it cannot leave, and in a
    /// direction of its own, so the words around it stay the app's and in their order.
    public static func quoted(_ display: String) -> String {
        let inside = marked(display)
            .replacingOccurrences(of: "\u{201C}", with: "\\u{201C}")
            .replacingOccurrences(of: "\u{201D}", with: "\\u{201D}")
        return "\u{201C}\u{2068}\(inOrder(inside))\u{2069}\u{201D}"
    }
}
