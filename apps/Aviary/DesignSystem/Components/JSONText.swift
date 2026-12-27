import SwiftUI

/// Pretty printed JSON as plain, selectable, monospaced text that wraps. Keys are semibold and in
/// the colour of links; strings and numbers have the regular weight. The caller gives the text
/// already ordered and indented. The view never reads the text as markup or as a link, bounds it
/// at 1 MiB, and takes any input: text that is not JSON is simply shown without colours.
public struct JSONText: View {
    /// The most text the view takes.
    public static let maxBytes = 1_048_576
    /// Above this many bytes the text is shown without colours, to keep the view quick.
    public static let maxColouredBytes = 200_000

    let text: String

    public init(_ text: String) { self.text = text }

    public var body: some View {
        Text(Self.attributed(text))
            .font(Font.av(Tokens.textStyle("mono")))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The kinds of text the colours tell apart.
    enum Token: Equatable {
        case key, string, number, other
    }

    /// Splits `text` into runs of one kind. Never fails; the runs joined give back the text.
    static func tokens(_ text: String) -> [(token: Token, text: String)] {
        var runs: [(Token, String)] = []
        let chars = Array(text.unicodeScalars)
        var i = 0
        var other = String.UnicodeScalarView()
        func flush() {
            if !other.isEmpty {
                runs.append((.other, String(other)))
                other = String.UnicodeScalarView()
            }
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\"" {
                var j = i + 1
                while j < chars.count, chars[j] != "\"" {
                    j += chars[j] == "\\" ? 2 : 1
                }
                let end = min(j + 1, chars.count)
                var k = end
                while k < chars.count, chars[k] == " " { k += 1 }
                let isKey = k < chars.count && chars[k] == ":"
                flush()
                var piece = String.UnicodeScalarView()
                piece.append(contentsOf: chars[i..<end])
                runs.append((isKey ? .key : .string, String(piece)))
                i = end
            } else if c == "-" || ("0"..."9").contains(c) {
                var j = i + 1
                while j < chars.count,
                    ("0"..."9").contains(chars[j]) || ".eE+-".unicodeScalars.contains(chars[j])
                {
                    j += 1
                }
                flush()
                var piece = String.UnicodeScalarView()
                piece.append(contentsOf: chars[i..<j])
                runs.append((.number, String(piece)))
                i = j
            } else {
                other.append(c)
                i += 1
            }
        }
        flush()
        return runs
    }

    static func attributed(_ text: String) -> AttributedString {
        var bounded = text
        if bounded.utf8.count > maxBytes {
            bounded = String(decoding: Array(bounded.utf8.prefix(maxBytes)), as: UTF8.self)
        }
        guard bounded.utf8.count <= maxColouredBytes else {
            var plain = AttributedString(bounded)
            plain.foregroundColor = Color.av.textPrimary
            return plain
        }
        var out = AttributedString()
        for run in tokens(bounded) {
            var piece = AttributedString(run.text)
            switch run.token {
            case .key:
                // The weight tells a key from a value without the colour.
                piece.foregroundColor = Color.av.link
                piece.font = Font.av(Tokens.textStyle("mono")).weight(.semibold)
            case .string: piece.foregroundColor = Color.av.textPrimary
            case .number: piece.foregroundColor = Color.av.relaxed
            case .other: piece.foregroundColor = Color.av.textSecondary
            }
            out.append(piece)
        }
        return out
    }
}

#Preview("JSONText · Dark") {
    PreviewPanel(scheme: .dark) { JSONTextGallery() }
}

#Preview("JSONText · Light") {
    PreviewPanel(scheme: .light) { JSONTextGallery() }
}

private struct JSONTextGallery: View {
    var body: some View {
        JSONText("{\n  \"command\": \"swift test\",\n  \"timeout\": 120000,\n  \"flags\": []\n}")
            .frame(width: 320)
    }
}
