import Foundation

/// A text that somebody else chose, made safe to stand between a program's own words. A log or an
/// export file holds names that a stranger may have written, and none may pass for an answer.
public enum ShownText {
    /// The most characters (Unicode scalars) of the text that are shown.
    public static let limit = 64

    /// `text` in quotes, cut at `limit` with a count of the rest. Characters that move the text or
    /// begin a new line are escapes, and a quote or a backslash inside has a backslash before it,
    /// so the text cannot end its own quotes. Always one line.
    public static func quoted(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let rest = scalars.dropFirst(limit).count
        var out = "\""
        for scalar in scalars.prefix(limit) {
            if scalar == "\"" || scalar == "\\" { out += "\\" }
            out += escaped(scalar)
        }
        out += "\""
        return rest == 0 ? out : out + " and \(rest) more characters"
    }

    /// A character of the Unicode categories Cc, Cf, Zl and Zp as `\u{202E}`, any other as it is.
    static func escaped(_ scalar: Unicode.Scalar) -> String {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
            "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
        default: String(Character(scalar))
        }
    }
}
