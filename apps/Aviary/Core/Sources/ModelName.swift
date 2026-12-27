import Foundation

/// The short name of a model: the family and the version, such as
/// "Haiku 4.5" for `claude-haiku-4-5-20251001`. Every place that shows a model shows this name;
/// the full id stays in the help text and in what is saved.
public enum ModelName {
    /// The longest an unknown id is shown; a longer one is cut in the middle.
    public static let unknownLimit = 32

    /// The short name of a model id. Known shapes:
    /// - `claude-<family>-<n>[-<n>...][-<date>]`, such as `claude-opus-4-7` ("Opus 4.7");
    /// - `claude-<n>[-<n>...]-<family>[-<date>]`, the older order, such as
    ///   `claude-3-5-sonnet-20241022` ("Sonnet 3.5");
    /// - a family alone, such as `opus` ("Opus");
    /// - each of them with a bracket tag at the end, such as `[1m]` ("Opus 4.6 1M").
    ///
    /// A date is eight digits and is left out, as is `-latest`. Any other id is shown as it is,
    /// cut in the middle past `unknownLimit` characters.
    public static func short(_ id: String) -> String {
        guard let parsed = parse(id) else {
            return RunSettingsText.middleCut(id, limit: unknownLimit)
        }
        var out = parsed.family.prefix(1).uppercased() + parsed.family.dropFirst()
        if !parsed.version.isEmpty { out += " " + parsed.version.joined(separator: ".") }
        if let tag = parsed.tag { out += " " + tag.uppercased() }
        return out
    }

    /// Whether the id names a family with a version, so its short name says all the id says
    /// apart from a date.
    public static func hasVersion(_ id: String) -> Bool {
        guard let parsed = parse(id) else { return false }
        return !parsed.version.isEmpty
    }

    struct Parsed: Equatable {
        let family: String
        let version: [String]
        let tag: String?
    }

    static func parse(_ id: String) -> Parsed? {
        var rest = Substring(id)
        var tag: String?
        if rest.hasSuffix("]"), let open = rest.lastIndex(of: "[") {
            let inner = rest[rest.index(after: open)..<rest.index(before: rest.endIndex)]
            guard !inner.isEmpty, inner.count <= 8, inner.allSatisfy(isWordOrDigit) else {
                return nil
            }
            tag = String(inner)
            rest = rest[..<open]
        }
        var parts = rest.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if let last = parts.last, parts.count > 1, last == "latest" || isDate(last) {
            parts.removeLast()
        }
        if parts.count == 1 {
            guard isWord(parts[0]) else { return nil }
            return Parsed(family: parts[0], version: [], tag: tag)
        }
        guard parts.count >= 3, ModelCatalog.shared.idPrefixes.contains(parts[0] + "-") else {
            return nil
        }
        let body = Array(parts.dropFirst())
        if isWord(body[0]), body.dropFirst().allSatisfy(isVersionPart) {
            return Parsed(family: body[0], version: Array(body.dropFirst()), tag: tag)
        }
        if let family = body.last, isWord(family), body.dropLast().allSatisfy(isVersionPart) {
            return Parsed(family: family, version: Array(body.dropLast()), tag: tag)
        }
        return nil
    }

    private static func isWord(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 24
            && text.allSatisfy { $0.isASCII && $0.isLowercase && $0.isLetter }
    }

    private static func isVersionPart(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 3 && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isDate(_ text: String) -> Bool {
        text.count == 8 && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isWordOrDigit(_ char: Character) -> Bool {
        char.isASCII && (char.isLowercase || char.isNumber)
    }
}
