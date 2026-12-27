/// The width text takes on a terminal, in columns. A character counts 2 when it is East Asian
/// wide or full width or shown as an emoji, else 1. A combining mark joins its base character,
/// so it adds nothing. This is an approximation of `wcwidth`; it is enough for table columns.
enum TextWidth {
    static func of(_ text: String) -> Int {
        text.reduce(0) { $0 + of($1) }
    }

    static func of(_ character: Character) -> Int {
        guard let first = character.unicodeScalars.first else { return 0 }
        if character.unicodeScalars.contains(where: { $0.value == 0xFE0F }) { return 2 }
        if first.properties.isEmojiPresentation { return 2 }
        return isWide(first.value) ? 2 : 1
    }

    private static func isWide(_ value: UInt32) -> Bool {
        switch value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF,
            0x4E00...0x9FFF, 0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
            0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    static let ellipsis = "…"

    /// `text` cut to at most `width` columns, ending in an ellipsis when it was cut.
    static func truncate(_ text: String, to width: Int) -> String {
        guard of(text) > width else { return text }
        guard width > 0 else { return "" }
        var out = ""
        var used = 0
        for character in text {
            let size = of(character)
            if used + size > width - 1 { break }
            out.append(character)
            used += size
        }
        return out + ellipsis
    }

    /// `text` with spaces after it (left) or before it (right) up to `width` columns.
    static func pad(_ text: String, to width: Int, right: Bool = false) -> String {
        let fill = String(repeating: " ", count: Swift.max(0, width - of(text)))
        return right ? fill + text : text + fill
    }
}
