import Foundation

/// The words of a tool call in a list. The adapter writes a call as the tool's name and its input
/// as JSON; a list says "Bash: npm test" instead. The event keeps the whole input, which the
/// window of the row shows.
public enum ToolCallText {
    /// The input that says what a call is about, the most telling one first.
    static let keys = [
        "command", "file_path", "notebook_path", "path", "pattern", "query", "url", "description",
        "prompt",
    ]

    /// "Bash: npm test" for `Bash {"command":"npm test"}`; any other text as it is. The summary of
    /// an event is cut at a length, so the JSON may have no end: the text then ends in "…".
    public static func words(_ summary: String) -> String {
        guard let space = summary.firstIndex(of: " "), space > summary.startIndex else {
            return summary
        }
        let input = summary[summary.index(after: space)...]
        guard input.hasPrefix("{") else { return summary }
        for key in keys {
            guard let value = value(of: key, in: input), !value.isEmpty else { continue }
            return "\(summary[..<space]): \(value)"
        }
        return summary
    }

    /// The text of a key of a JSON object that may be cut, in one line. A quote inside a text has
    /// a backslash before it, so a key named inside another text is never found.
    private static func value(of key: String, in json: Substring) -> String? {
        let pattern = "\"\(key)\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)(\")?"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let text = String(json)
        guard
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        let isWhole = match.range(at: 2).location != NSNotFound
        guard let decoded = decode(String(text[range])) else { return nil }
        let line = decoded.split(whereSeparator: { $0.isNewline || $0 == "\t" || $0 == " " })
            .joined(separator: " ")
        return isWhole ? line : line + "\u{2026}"
    }

    /// The text behind the escapes. Of a text that was cut inside `\u00e9` the last letters go.
    private static func decode(_ escaped: String) -> String? {
        var part = escaped
        for _ in 0...6 {
            if let text = try? JSONDecoder().decode(String.self, from: Data("\"\(part)\"".utf8)) {
                return text
            }
            guard !part.isEmpty else { return nil }
            part.removeLast()
        }
        return nil
    }
}
