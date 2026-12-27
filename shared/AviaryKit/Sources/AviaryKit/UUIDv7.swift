import Foundation

/// A UUID of version 7 (RFC 9562): 48 bits of Unix time in milliseconds, then random bits, so the
/// text sorts by time. Written in lower case, 8-4-4-4-12.
public enum UUIDv7 {
    /// Builds a UUIDv7 from a time and ten random bytes. Only the low 12 bits of the first two
    /// random bytes and the low 62 bits of the other eight are used; version and variant bits are
    /// set. Fixed inputs give a fixed text, which the tests use.
    public static func make(unixMilliseconds: UInt64, random: [UInt8]) -> String {
        precondition(random.count == 10, "UUIDv7 needs ten random bytes")
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 {
            bytes[index] = UInt8(truncatingIfNeeded: unixMilliseconds >> UInt64(8 * (5 - index)))
        }
        bytes[6] = 0x70 | (random[0] & 0x0F)
        bytes[7] = random[1]
        bytes[8] = 0x80 | (random[2] & 0x3F)
        for index in 3..<10 { bytes[6 + index] = random[index] }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let chars = Array(hex)
        func part(_ range: Range<Int>) -> String { String(chars[range]) }
        return [part(0..<8), part(8..<12), part(12..<16), part(16..<20), part(20..<32)]
            .joined(separator: "-")
    }

    /// A new UUIDv7 for the current time with random bytes from the system generator.
    public static func generate(now: Date = Date()) -> String {
        var generator = SystemRandomNumberGenerator()
        let random = (0..<10).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        let milliseconds = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        return make(unixMilliseconds: milliseconds, random: random)
    }

    /// True for a lower-case UUID text of version 7 and variant 10.
    public static func isValid(_ text: String) -> Bool {
        let chars = Array(text.utf8)
        guard chars.count == 36 else { return false }
        for (index, char) in chars.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                if char != UInt8(ascii: "-") { return false }
            } else if !((48...57).contains(char) || (97...102).contains(char)) {
                return false
            }
        }
        return chars[14] == UInt8(ascii: "7")
            && ["8", "9", "a", "b"].contains(Character(UnicodeScalar(chars[19])))
    }
}
