import Foundation

/// A path into a configuration tree, written `run.network.allow[2].host`.
///
/// A path is a list of steps: a mapping key or a sequence index. The text form is what
/// `Diagnostic.keyPath` holds. A key that is empty or contains `.`, `[`, `]`, `"`, `\` or a
/// control character is written in the quoted form `["a.b"]` (with `\"` and `\\` escapes), so
/// `KeyPath(parsing: path.description)` always gives back an equal path. The empty path is the
/// root and prints as an empty string.
public struct KeyPath: Sendable, Hashable, CustomStringConvertible {
    /// One step of a path.
    public enum Component: Sendable, Hashable {
        /// A mapping key.
        case key(String)
        /// A 0-based sequence index.
        case index(Int)
    }

    /// The steps, root first.
    public let components: [Component]

    /// The root path (no steps).
    public init() { components = [] }

    /// A path from steps. An index below 0 is a programming error and traps.
    public init(_ components: [Component]) {
        for case .index(let i) in components { precondition(i >= 0, "negative index in KeyPath") }
        self.components = components
    }

    /// A path of mapping keys only, such as `KeyPath(keys: "run", "network", "mode")`.
    public init(keys: String...) { self.init(keys.map { .key($0) }) }

    /// True for the root path.
    public var isRoot: Bool { components.isEmpty }

    /// This path with a mapping key added.
    public func appending(key: String) -> KeyPath { KeyPath(components + [.key(key)]) }

    /// This path with a sequence index added.
    public func appending(index: Int) -> KeyPath { KeyPath(components + [.index(index)]) }

    /// This path without its last step, or the root when it is already the root.
    public var parent: KeyPath { KeyPath(Array(components.dropLast())) }

    /// The text form, such as `run.network.allow[2].host`.
    public var description: String {
        var out = ""
        for component in components {
            switch component {
            case .index(let i):
                out += "[\(i)]"
            case .key(let key):
                if Self.isBare(key) {
                    if !out.isEmpty { out += "." }
                    out += key
                } else {
                    out += "[\"" + Self.escape(key) + "\"]"
                }
            }
        }
        return out
    }

    /// A failure to read the text form.
    public struct ParseError: Error, Equatable, Sendable, LocalizedError {
        /// What is wrong.
        public let message: String
        /// 0-based character offset in the text where it went wrong.
        public let offset: Int

        /// A parse failure at a character offset.
        public init(message: String, offset: Int) {
            self.message = message
            self.offset = offset
        }

        /// The message with the offset.
        public var errorDescription: String? { "\(message) (at character \(offset))" }
    }

    /// Reads the text form. The empty string is the root path. Throws `ParseError` for an empty
    /// key (`a..b`), an unclosed bracket, a negative or non-numeric index, a leading zero in an
    /// index, or text after a closing bracket that is not `.` or `[`.
    public init(parsing text: String) throws {
        let chars = Array(text)
        var parts: [Component] = []
        var i = 0
        var expectKey = true  // true at the start and right after a dot
        while i < chars.count {
            let c = chars[i]
            if c == "[" {
                guard !(expectKey && i > 0) else {
                    throw ParseError(message: "expected a key after `.`", offset: i)
                }
                i += 1
                if i < chars.count, chars[i] == "\"" {
                    i += 1
                    var key = ""
                    var closed = false
                    while i < chars.count {
                        let d = chars[i]
                        if d == "\\" {
                            guard i + 1 < chars.count, chars[i + 1] == "\"" || chars[i + 1] == "\\"
                            else {
                                throw ParseError(message: "bad escape in quoted key", offset: i)
                            }
                            key.append(chars[i + 1])
                            i += 2
                        } else if d == "\"" {
                            closed = true
                            i += 1
                            break
                        } else {
                            key.append(d)
                            i += 1
                        }
                    }
                    guard closed else {
                        throw ParseError(message: "unclosed quoted key", offset: i)
                    }
                    guard i < chars.count, chars[i] == "]" else {
                        throw ParseError(message: "expected `]` after quoted key", offset: i)
                    }
                    i += 1
                    parts.append(.key(key))
                } else {
                    var digits = ""
                    while i < chars.count, chars[i] != "]" {
                        digits.append(chars[i])
                        i += 1
                    }
                    guard i < chars.count else {
                        throw ParseError(message: "unclosed `[`", offset: i)
                    }
                    guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                        digits == "0" || !digits.hasPrefix("0"), let n = Int(digits)
                    else {
                        throw ParseError(
                            message: "index must be a whole number without leading zeros",
                            offset: i - digits.count)
                    }
                    i += 1
                    parts.append(.index(n))
                }
                expectKey = false
                if i < chars.count {
                    if chars[i] == "." {
                        i += 1
                        expectKey = true
                        guard i < chars.count else {
                            throw ParseError(message: "path ends with `.`", offset: i)
                        }
                    } else if chars[i] != "[" {
                        throw ParseError(message: "expected `.` or `[` after `]`", offset: i)
                    }
                }
            } else {
                guard expectKey else {
                    throw ParseError(message: "expected `.` or `[`", offset: i)
                }
                var key = ""
                while i < chars.count, chars[i] != ".", chars[i] != "[" {
                    let d = chars[i]
                    if d == "]" || d == "\"" || d == "\\" || Self.isControl(d) {
                        throw ParseError(
                            message: "`\(d)` needs the quoted form [\"...\"]", offset: i)
                    }
                    key.append(d)
                    i += 1
                }
                guard !key.isEmpty else { throw ParseError(message: "empty key", offset: i) }
                parts.append(.key(key))
                expectKey = false
                if i < chars.count, chars[i] == "." {
                    i += 1
                    expectKey = true
                    guard i < chars.count else {
                        throw ParseError(message: "path ends with `.`", offset: i)
                    }
                }
            }
        }
        self.components = parts
    }

    private static func isControl(_ c: Character) -> Bool {
        c.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
    }

    private static func isBare(_ key: String) -> Bool {
        !key.isEmpty && !key.contains { ".[]\"\\".contains($0) || isControl($0) }
    }

    private static func escape(_ key: String) -> String {
        key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
            of: "\"", with: "\\\"")
    }
}
