import Foundation

// The strict mode of canonical JSON: the I-JSON rules on top
// of RFC 8785. No `null`, no duplicate key, no integer beyond 2^53. The older API in
// `CanonicalJSON.swift` is unchanged.

extension CanonicalJSON {
    /// The largest integer the strict mode accepts: 2^53.
    public static let maxStrictInteger: Double = 9_007_199_254_740_992

    /// How deep a value may be nested; the outer array or object is level 1.
    public static let maxStrictDepth = 64

    /// Why a value or a text is not strict canonical JSON.
    public enum StrictViolation: Error, Equatable, Sendable {
        case null(path: String)
        case integerTooLarge(path: String)
        case duplicateKey(String)
        case notFinite(path: String)
        case syntax(String)
        /// A member name with a byte above 0x7F: two languages may compare such names
        /// differently.
        case nameNotASCII(path: String)
        /// More than `maxStrictDepth` levels.
        case tooDeep(path: String)
    }

    /// The canonical bytes of `value`, refusing `null` and any whole number beyond 2^53.
    public static func encodeStrict(_ value: JSONValue) throws -> Data {
        try checkStrict(value, path: "$")
        return try encode(value)
    }

    /// Checks a value against the strict rules.
    public static func checkStrict(_ value: JSONValue, path: String = "$") throws {
        try checkStrict(value, path: path, depth: 0)
    }

    private static func checkStrict(_ value: JSONValue, path: String, depth: Int) throws {
        switch value {
        case .null:
            throw StrictViolation.null(path: path)
        case .bool, .string:
            return
        case .number(let number):
            guard number.isFinite else { throw StrictViolation.notFinite(path: path) }
            if number == number.rounded(), abs(number) > maxStrictInteger {
                throw StrictViolation.integerTooLarge(path: path)
            }
        case .array(let elements):
            guard depth < maxStrictDepth else { throw StrictViolation.tooDeep(path: path) }
            for (index, element) in elements.enumerated() {
                try checkStrict(element, path: "\(path)[\(index)]", depth: depth + 1)
            }
        case .object(let members):
            guard depth < maxStrictDepth else { throw StrictViolation.tooDeep(path: path) }
            for name in members.keys.sorted() {
                guard name.utf8.allSatisfy({ $0 < 0x80 }) else {
                    throw StrictViolation.nameNotASCII(path: "\(path).\(name)")
                }
                if let member = members[name] {
                    try checkStrict(member, path: "\(path).\(name)", depth: depth + 1)
                }
            }
        }
    }

    /// True when the two values are the same, with every text and name compared by its UTF-8
    /// bytes. `==` on a Swift `String` takes one and two code points of one letter as
    /// equal; two forms of one text are two texts here.
    public static func identical(_ one: JSONValue?, _ other: JSONValue?) -> Bool {
        switch (one, other) {
        case (nil, nil): return true
        case (.string(let a)?, .string(let b)?): return a.utf8.elementsEqual(b.utf8)
        case (.array(let a)?, .array(let b)?):
            return a.count == b.count && zip(a, b).allSatisfy { identical($0, $1) }
        case (.object(let a)?, .object(let b)?):
            guard a.count == b.count else { return false }
            return a.allSatisfy { name, value in
                guard let found = b.index(forKey: name) else { return false }
                return b[found].key.utf8.elementsEqual(name.utf8)
                    && identical(value, b[found].value)
            }
        default: return one == other
        }
    }

    /// Reads JSON text under the strict rules: a `null`, a duplicate key (in any object), a
    /// name that is not ASCII, a whole number beyond 2^53, more than `maxStrictDepth` levels, or
    /// any text that is not one JSON value (RFC 8259) is refused. A text comes back with the
    /// bytes it had: nothing is repaired or dropped, also not a U+FEFF at its start.
    public static func parseStrict(_ data: Data) throws -> JSONValue {
        var parser = StrictParser(bytes: [UInt8](data))
        let value = try parser.value(path: .root)
        parser.skipSpace()
        guard parser.index == parser.bytes.count else {
            throw StrictViolation.syntax("trailing text")
        }
        return value
    }

    /// True when JSON text has more than `maxStrictDepth` levels. It counts brackets outside of
    /// strings, in one pass and without recursion, so it can go before a reader that has no limit
    /// of its own (`JSONDecoder` ends the program on a deep text). Text that is no JSON gets an
    /// answer too; the reader after it refuses that.
    public static func isTooDeep(_ text: some Sequence<UInt8>) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in text {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
                if depth > maxStrictDepth { return true }
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            default: break
            }
        }
        return false
    }
}

/// Where the parser is. The text is made only for an error: made for each member, a long name
/// around many short ones took time that grows with the square of the size.
private indirect enum StrictPath {
    case root
    case name(StrictPath, String)
    case index(StrictPath, Int)

    var text: String {
        switch self {
        case .root: "$"
        case .name(let outer, let name): "\(outer.text).\(name)"
        case .index(let outer, let index): "\(outer.text)[\(index)]"
        }
    }
}

private struct StrictParser {
    let bytes: [UInt8]
    var index = 0
    /// The arrays and objects that are open now.
    var depth = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    /// Opens an array or an object. The limit also bounds the recursion of `value`, so no text
    /// can use up the stack of the program that reads it.
    mutating func open(path: StrictPath) throws {
        guard depth < CanonicalJSON.maxStrictDepth else {
            throw CanonicalJSON.StrictViolation.tooDeep(path: path.text)
        }
        depth += 1
        index += 1
    }

    mutating func skipSpace() {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    }

    mutating func value(path: StrictPath) throws -> JSONValue {
        skipSpace()
        guard index < bytes.count else { throw CanonicalJSON.StrictViolation.syntax("end of text") }
        switch bytes[index] {
        case UInt8(ascii: "{"): return try object(path: path)
        case UInt8(ascii: "["): return try array(path: path)
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"):
            try literal("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try literal("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try literal("null")
            throw CanonicalJSON.StrictViolation.null(path: path.text)
        default: return try number(path: path)
        }
    }

    mutating func literal(_ word: String) throws {
        let expected = Array(word.utf8)
        guard index + expected.count <= bytes.count,
            Array(bytes[index..<index + expected.count]) == expected
        else { throw CanonicalJSON.StrictViolation.syntax("bad literal at \(index)") }
        index += expected.count
    }

    mutating func object(path: StrictPath) throws -> JSONValue {
        try open(path: path)
        defer { depth -= 1 }
        var members: [String: JSONValue] = [:]
        skipSpace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            return .object(members)
        }
        while true {
            skipSpace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else {
                throw CanonicalJSON.StrictViolation.syntax("expected a name at \(index)")
            }
            let name = try string()
            guard name.utf8.allSatisfy({ $0 < 0x80 }) else {
                throw CanonicalJSON.StrictViolation.nameNotASCII(path: "\(path.text).\(name)")
            }
            if members[name] != nil { throw CanonicalJSON.StrictViolation.duplicateKey(name) }
            skipSpace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else {
                throw CanonicalJSON.StrictViolation.syntax("expected : at \(index)")
            }
            index += 1
            members[name] = try value(path: .name(path, name))
            skipSpace()
            guard index < bytes.count else {
                throw CanonicalJSON.StrictViolation.syntax("end of text")
            }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
            } else if bytes[index] == UInt8(ascii: "}") {
                index += 1
                return .object(members)
            } else {
                throw CanonicalJSON.StrictViolation.syntax("expected , or } at \(index)")
            }
        }
    }

    mutating func array(path: StrictPath) throws -> JSONValue {
        try open(path: path)
        defer { depth -= 1 }
        var elements: [JSONValue] = []
        skipSpace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
            index += 1
            return .array(elements)
        }
        while true {
            elements.append(try value(path: .index(path, elements.count)))
            skipSpace()
            guard index < bytes.count else {
                throw CanonicalJSON.StrictViolation.syntax("end of text")
            }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
            } else if bytes[index] == UInt8(ascii: "]") {
                index += 1
                return .array(elements)
            } else {
                throw CanonicalJSON.StrictViolation.syntax("expected , or ] at \(index)")
            }
        }
    }

    mutating func hex4() throws -> UInt32 {
        // Four hex digits and nothing else: `UInt32(_:radix:)` alone would take a sign.
        var code: UInt32 = 0
        for offset in 0..<4 {
            guard index + offset < bytes.count,
                let digit = Character(Unicode.Scalar(bytes[index + offset])).hexDigitValue
            else { throw CanonicalJSON.StrictViolation.syntax("bad \\u escape at \(index)") }
            code = code << 4 | UInt32(digit)
        }
        index += 4
        return code
    }

    mutating func string() throws -> String {
        index += 1
        var out = [UInt8]()
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == UInt8(ascii: "\"") {
                // Not `String(bytes:encoding:)`: it drops a U+FEFF at the start.
                guard let text = String(validating: out, as: UTF8.self) else {
                    throw CanonicalJSON.StrictViolation.syntax("string is not UTF-8")
                }
                return text
            }
            if byte < 0x20 { throw CanonicalJSON.StrictViolation.syntax("control character") }
            guard byte == UInt8(ascii: "\\") else {
                out.append(byte)
                continue
            }
            guard index < bytes.count else { break }
            let escape = bytes[index]
            index += 1
            switch escape {
            case UInt8(ascii: "\""): out.append(0x22)
            case UInt8(ascii: "\\"): out.append(0x5C)
            case UInt8(ascii: "/"): out.append(0x2F)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"):
                var code = try hex4()
                if (0xD800..<0xDC00).contains(code) {
                    guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"),
                        bytes[index + 1] == UInt8(ascii: "u")
                    else { throw CanonicalJSON.StrictViolation.syntax("lone surrogate") }
                    index += 2
                    let low = try hex4()
                    guard (0xDC00..<0xE000).contains(low) else {
                        throw CanonicalJSON.StrictViolation.syntax("lone surrogate")
                    }
                    code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                }
                guard let scalar = Unicode.Scalar(code) else {
                    throw CanonicalJSON.StrictViolation.syntax("lone surrogate")
                }
                out.append(contentsOf: Array(String(Character(scalar)).utf8))
            default: throw CanonicalJSON.StrictViolation.syntax("bad escape at \(index)")
            }
        }
        throw CanonicalJSON.StrictViolation.syntax("unterminated string")
    }

    private func peek() -> UInt8? { index < bytes.count ? bytes[index] : nil }

    /// Passes over one digit or more; false when there is none.
    private mutating func digits() -> Bool {
        let start = index
        while let byte = peek(), (48...57).contains(byte) { index += 1 }
        return index > start
    }

    mutating func number(path: StrictPath) throws -> JSONValue {
        // The grammar of RFC 8259, before `Double(_:)`, which takes `01`, `+1`, `.5` and `1.`.
        let start = index
        let bad = CanonicalJSON.StrictViolation.syntax("bad number at \(start)")
        var isWhole = true
        if peek() == UInt8(ascii: "-") { index += 1 }
        if peek() == UInt8(ascii: "0") {
            index += 1
        } else {
            guard digits() else { throw bad }
        }
        if peek() == UInt8(ascii: ".") {
            isWhole = false
            index += 1
            guard digits() else { throw bad }
        }
        if peek() == UInt8(ascii: "e") || peek() == UInt8(ascii: "E") {
            isWhole = false
            index += 1
            if peek() == UInt8(ascii: "+") || peek() == UInt8(ascii: "-") { index += 1 }
            guard digits() else { throw bad }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        guard let number = Double(text) else { throw bad }
        guard number.isFinite else {
            throw CanonicalJSON.StrictViolation.notFinite(path: path.text)
        }
        // A whole-number token is checked as an integer, so 2^53 + 1 is not rounded to 2^53.
        if isWhole {
            guard let integer = Int64(text), integer.magnitude <= 1 << 53
            else { throw CanonicalJSON.StrictViolation.integerTooLarge(path: path.text) }
        } else if number == number.rounded(), abs(number) > CanonicalJSON.maxStrictInteger {
            throw CanonicalJSON.StrictViolation.integerTooLarge(path: path.text)
        }
        return .number(number)
    }
}
