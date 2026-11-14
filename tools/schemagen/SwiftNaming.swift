import Foundation

/// Swift names for schema keys, enum values and type locations, and Swift literal syntax.
enum SwiftNaming {
    /// Words that need backticks as an identifier.
    static let keywords: Set<String> = [
        "Any", "Self", "Type", "as", "associatedtype", "break", "case", "catch", "class",
        "continue", "default", "defer", "deinit", "do", "else", "enum", "extension",
        "fallthrough", "false", "fileprivate", "for", "func", "guard", "if", "import", "in",
        "init", "inout", "internal", "is", "let", "nil", "operator", "private", "protocol",
        "public", "repeat", "rethrows", "return", "self", "static", "struct", "subscript",
        "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while",
    ]

    /// Type names a generated nested type must not take: they would shadow a standard type or
    /// clash with Swift's metatype syntax (`X.Type`, `X.Protocol`). Such a name gets `Value`.
    static let reservedTypeNames: Set<String> = [
        "Any", "Array", "Bool", "Codable", "Dictionary", "Double", "Equatable", "Error",
        "Hashable", "Int", "JSONValue", "Never", "Optional", "Protocol", "Self", "Sendable",
        "String", "Type",
    ]

    /// Splits on every character that is not a letter or digit; camel case inside a word stays.
    static func words(_ text: String) -> [String] {
        text.split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// `guestOS` -> `GuestOS`, `open-network` -> `OpenNetwork`.
    static func upperCamel(_ text: String) -> String {
        words(text).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    /// `open-network` -> `openNetwork`, `ubuntu-24.04` -> `ubuntu2404`, `run-end` -> `runEnd`.
    static func lowerCamel(_ text: String) -> String {
        let upper = upperCamel(text)
        guard let first = upper.first else { return upper }
        var result = first.lowercased() + upper.dropFirst()
        if result.first?.isNumber == true { result = "v" + result }
        return result
    }

    /// A component of a nested type name.
    static func typeComponent(_ text: String) -> String {
        let name = upperCamel(text)
        return reservedTypeNames.contains(name) ? name + "Value" : name
    }

    /// True when `text` is usable as a Swift identifier as it stands (perhaps with backticks).
    static func isPlainIdentifier(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, first.isASCII,
            first == "_" || CharacterSet.letters.contains(first)
        else { return false }
        return text.unicodeScalars.allSatisfy {
            $0.isASCII && ($0 == "_" || CharacterSet.alphanumerics.contains($0))
        } && first.properties.isLowercase
    }

    /// The identifier as written in a declaration: backticks around keywords.
    static func declared(_ identifier: String) -> String {
        keywords.contains(identifier) ? "`\(identifier)`" : identifier
    }

    /// A Swift string literal.
    static func stringLiteral(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    result += "\\u{\(String(scalar.value, radix: 16))}"
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    /// An integer literal, grouped in threes from five digits on (swift-format's
    /// GroupNumericLiterals rule).
    static func integerLiteral(_ value: Int) -> String {
        let digits = String(value.magnitude)
        let sign = value < 0 ? "-" : ""
        guard digits.count >= 5 else { return sign + digits }
        var groups: [String] = []
        var rest = Substring(digits)
        while rest.count > 3 {
            groups.insert(String(rest.suffix(3)), at: 0)
            rest = rest.dropLast(3)
        }
        groups.insert(String(rest), at: 0)
        return sign + groups.joined(separator: "_")
    }
}
