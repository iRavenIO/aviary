import Foundation

/// A JSON value as RFC 8785 sees it: numbers are IEEE 754 doubles.
///
/// Object keys live in a Swift dictionary, so two keys that differ only by Unicode
/// normalisation (precomposed and decomposed forms) count as the same key. Configuration keys
/// are ASCII, so this does not arise for `configHash`.
public enum JSONValue: Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// A number from an integer, or `nil` when the integer has no exact double (beyond 2^53
    /// in magnitude, for most values).
    public init?(exactly integer: some BinaryInteger) {
        guard let value = Double(exactly: integer) else { return nil }
        self = .number(value)
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .number(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

/// The JSON Canonicalization Scheme of RFC 8785 (ruling Q8 of the M0 plan): object members
/// sorted by the UTF-16 code units of their names, no whitespace, UTF-8, strings escaped and
/// numbers written as ECMAScript does.
public enum CanonicalJSON {
    /// The canonical bytes of `value`. Throws `internal` for NaN or an infinity, which JSON
    /// cannot hold.
    public static func encode(_ value: JSONValue) throws(AviaryError) -> Data {
        var out = ""
        try write(value, into: &out)
        return Data(out.utf8)
    }

    /// The canonical text of `value`.
    public static func string(_ value: JSONValue) throws(AviaryError) -> String {
        var out = ""
        try write(value, into: &out)
        return out
    }

    /// The canonical bytes of an `Encodable` value, encoded first with `JSONEncoder`'s default
    /// strategies. Integers without an exact double are refused rather than rounded.
    public static func encode(_ value: some Encodable) throws(AviaryError) -> Data {
        try encode(jsonValue(of: value))
    }

    /// The SHA-256, as lowercase hex, of the canonical bytes of `value`.
    public static func hash(_ value: JSONValue) throws(AviaryError) -> String {
        ContentHash.sha256Hex(try encode(value))
    }

    /// The SHA-256, as lowercase hex, of the canonical bytes of an `Encodable` value.
    public static func hash(_ value: some Encodable) throws(AviaryError) -> String {
        ContentHash.sha256Hex(try encode(value))
    }

    /// The `JSONValue` of an `Encodable` value.
    public static func jsonValue(of value: some Encodable) throws(AviaryError) -> JSONValue {
        let data: Data
        let object: Any
        do {
            data = try JSONEncoder().encode(value)
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw AviaryError(.internal, message: "The value cannot be written as JSON: \(error)")
        }
        return try convert(object)
    }

    // MARK: Writing

    private static func write(_ value: JSONValue, into out: inout String) throws(AviaryError) {
        switch value {
        case .null:
            out += "null"
        case .bool(let flag):
            out += flag ? "true" : "false"
        case .number(let number):
            out += try formatNumber(number)
        case .string(let text):
            writeString(text, into: &out)
        case .array(let elements):
            out += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { out += "," }
                try write(element, into: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            let names = members.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
            for (index, name) in names.enumerated() {
                if index > 0 { out += "," }
                writeString(name, into: &out)
                out += ":"
                if let member = members[name] {
                    try write(member, into: &out)
                }
            }
            out += "}"
        }
    }

    private static let hexDigits: [Character] = Array("0123456789abcdef")

    /// RFC 8785 section 3.2.2.2: the escapes of ECMAScript `JSON.stringify`. Only `"`, `\` and
    /// the controls below U+0020 are escaped; everything else is written as UTF-8.
    static func writeString(_ text: String, into out: inout String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x00..<0x20:
                out += "\\u00"
                out.append(hexDigits[Int(scalar.value >> 4)])
                out.append(hexDigits[Int(scalar.value & 0x0f)])
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    /// RFC 8785 section 3.2.2.3: ECMAScript `Number.prototype.toString` for a finite double.
    ///
    /// The shortest digits that read back as the same double come from Swift's own
    /// `Double.description`, which is shortest and closest; this function only lays those
    /// digits out the way ECMAScript does.
    public static func formatNumber(_ number: Double) throws(AviaryError) -> String {
        guard number.isFinite else {
            throw AviaryError(.internal, message: "JSON cannot hold \(number).")
        }
        if number == 0 {
            return "0"
        }
        if number < 0 {
            return "-" + (try formatNumber(-number))
        }
        let (digits, n) = try shortestDigits(number)
        let k = digits.count
        let s = String(decoding: digits, as: UTF8.self)
        if k <= n && n <= 21 {
            return s + String(repeating: "0", count: n - k)
        }
        if 0 < n && n <= 21 {
            return String(s.prefix(n)) + "." + String(s.dropFirst(n))
        }
        if -6 < n && n <= 0 {
            return "0." + String(repeating: "0", count: -n) + s
        }
        let exponent = n - 1
        let sign = exponent < 0 ? "-" : "+"
        let mantissa = k == 1 ? s : String(s.prefix(1)) + "." + String(s.dropFirst(1))
        return mantissa + "e" + sign + String(abs(exponent))
    }

    /// For a positive finite double, the digits `s` (no leading or trailing zero) and the
    /// exponent `n` of ECMAScript's definition: the value is `0.s * 10^n`.
    private static func shortestDigits(
        _ number: Double
    ) throws(AviaryError) -> (digits: [UInt8], n: Int) {
        let text = number.description
        var mantissa = Substring(text)
        var exponent = 0
        if let marker = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = text[..<marker]
            guard let parsed = Int(text[text.index(after: marker)...]) else {
                throw unexpectedDescription(text)
            }
            exponent = parsed
        }
        let integerPart: Substring
        let fractionPart: Substring
        if let point = mantissa.firstIndex(of: ".") {
            integerPart = mantissa[..<point]
            fractionPart = mantissa[mantissa.index(after: point)...]
        } else {
            integerPart = mantissa
            fractionPart = ""
        }
        var digits = Array(integerPart.utf8) + Array(fractionPart.utf8)
        guard !digits.isEmpty, digits.allSatisfy({ (0x30...0x39).contains($0) }) else {
            throw unexpectedDescription(text)
        }
        var n = integerPart.utf8.count + exponent
        let leadingZeros = digits.prefix { $0 == 0x30 }.count
        digits.removeFirst(leadingZeros)
        n -= leadingZeros
        while digits.last == 0x30 {
            digits.removeLast()
        }
        guard !digits.isEmpty else {
            throw unexpectedDescription(text)
        }
        return (digits, n)
    }

    private static func unexpectedDescription(_ text: String) -> AviaryError {
        AviaryError(.internal, message: "Unexpected number text \"\(text)\".")
    }

    // MARK: Foundation objects

    private static func convert(_ object: Any) throws(AviaryError) -> JSONValue {
        switch object {
        case is NSNull:
            return .null
        case let number as NSNumber:
            return try convert(number)
        case let text as String:
            return .string(text)
        case let elements as [Any]:
            var values: [JSONValue] = []
            values.reserveCapacity(elements.count)
            for element in elements {
                values.append(try convert(element))
            }
            return .array(values)
        case let members as [String: Any]:
            var values: [String: JSONValue] = [:]
            values.reserveCapacity(members.count)
            for (name, member) in members {
                values[name] = try convert(member)
            }
            return .object(values)
        default:
            throw AviaryError(
                .internal,
                message: "Unexpected JSON object of type \(type(of: object))."
            )
        }
    }

    private static func convert(_ number: NSNumber) throws(AviaryError) -> JSONValue {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return .bool(number.boolValue)
        }
        if number is NSDecimalNumber {
            return .number(number.doubleValue)
        }
        let kind = String(cString: number.objCType)
        let exact: Double?
        switch kind {
        case "c", "s", "i", "l", "q":
            exact = Double(exactly: number.int64Value)
        case "C", "S", "I", "L", "Q":
            exact = Double(exactly: number.uint64Value)
        default:
            exact = number.doubleValue
        }
        guard let value = exact else {
            throw AviaryError(
                .internal,
                message: "The integer \(number) has no exact JSON number (RFC 8785 uses doubles)."
            )
        }
        return .number(value)
    }
}
