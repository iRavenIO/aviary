/// Text that a server chose and that the app shows, such as the name of a sign-in provider.
enum DisplayName {
    private static let mostCharacters = 40
    private static let mostScalars = 80

    /// Without control characters, direction marks and other unseen characters, on one line and short.
    /// Nil when nothing is left to see.
    static func safe(_ text: String) -> String? {
        var kept = String.UnicodeScalarView()
        var space = false
        for scalar in text.unicodeScalars.prefix(1000) {
            if scalar.properties.isWhitespace {
                space = !kept.isEmpty
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator,
                .paragraphSeparator:
                continue
            default:
                if scalar.properties.isDefaultIgnorableCodePoint { continue }
            }
            if space { kept.append(" ") }
            space = false
            kept.append(scalar)
            if kept.count >= mostScalars { break }
        }
        var result = String(String(kept).prefix(mostCharacters))
        while result.last == " " { result.removeLast() }
        return result.isEmpty ? nil : result
    }
}
