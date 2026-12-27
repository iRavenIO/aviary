import SwiftUI

/// A value that a policy closes: the value and who closed it, and no control.
public struct ClosedValue: View {
    let value: String
    let note: String

    /// The words of a server's document: cut, and without signs that change how text reads.
    public static let limit = 300

    public init(_ value: String, note: String) {
        self.value = Self.safe(value)
        self.note = Self.safe(note)
    }

    static func safe(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if out.count >= limit {
                out.append("\u{2026}")
                break
            }
            switch scalar.properties.generalCategory {
            case .control where scalar != "\n", .format, .lineSeparator, .paragraphSeparator,
                .privateUse, .surrogate, .unassigned:
                out.append(" ")
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            Text(verbatim: value)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: note)
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
