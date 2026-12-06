import Foundation
import Synchronization

/// A ULID: 48-bit millisecond time and 80 random bits, written as 26 Crockford base32 characters.
public struct ULID: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public static let alphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// The 128-bit value; the top 48 bits are the time.
    public let value: UInt128

    public init(value: UInt128) {
        self.value = value
    }

    public init(timeMilliseconds: UInt64, random: [UInt8]) {
        var low: UInt128 = 0
        for byte in random.prefix(10) { low = (low << 8) | UInt128(byte) }
        let shift = 8 * UInt128(10 - min(random.count, 10))
        low <<= shift
        self.value = (UInt128(timeMilliseconds & 0xFFFF_FFFF_FFFF) << 80) | low
    }

    /// Parses the 26-character form. Returns nil on a wrong length, a character outside the
    /// alphabet, or a value that overflows 128 bits.
    public init?(string: String) {
        let chars = Array(string.uppercased())
        guard chars.count == 26 else { return nil }
        var acc: UInt128 = 0
        for (index, char) in chars.enumerated() {
            guard let digit = ULID.alphabet.firstIndex(of: char) else { return nil }
            if index == 0 && digit > 7 { return nil }
            acc = (acc << 5) | UInt128(digit)
        }
        self.value = acc
    }

    public var timeMilliseconds: UInt64 { UInt64(value >> 80) }

    public var string: String {
        var chars = [Character](repeating: "0", count: 26)
        var rest = value
        for index in stride(from: 25, through: 0, by: -1) {
            chars[index] = ULID.alphabet[Int(rest & 0x1F)]
            rest >>= 5
        }
        return String(chars)
    }

    public var description: String { string }

    public static func < (lhs: ULID, rhs: ULID) -> Bool { lhs.value < rhs.value }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let parsed = ULID(string: text) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Not a ULID: \(text)"))
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(string)
    }
}

/// Makes ULIDs. The clock and the random source are injectable so tests are deterministic.
/// Ids made by one generator are strictly increasing, also inside one millisecond.
public final class ULIDGenerator: Sendable {
    public typealias Clock = @Sendable () -> UInt64
    public typealias RandomSource = @Sendable (_ count: Int) -> [UInt8]

    private let clock: Clock
    private let random: RandomSource
    private let last = Mutex<UInt128>(0)

    public init(
        clock: @escaping Clock = {
            UInt64(Date().timeIntervalSince1970 * 1000)
        },
        random: @escaping RandomSource = { count in
            var generator = SystemRandomNumberGenerator()
            return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
        }
    ) {
        self.clock = clock
        self.random = random
    }

    public func next() -> ULID {
        let now = clock()
        return last.withLock { previous in
            let fresh = ULID(timeMilliseconds: now, random: random(10)).value
            // Same millisecond (or a clock that stepped back): count up from the last id.
            let candidate = fresh > previous ? fresh : previous &+ 1
            previous = candidate
            return ULID(value: candidate)
        }
    }
}

/// The prefix of one kind of id, such as `run_`.
public protocol IDPrefix: Sendable {
    static var prefix: String { get }
}

public enum RunIDPrefix: IDPrefix { public static let prefix = "run_" }
public enum ImageIDPrefix: IDPrefix { public static let prefix = "img_" }
public enum BaseImageIDPrefix: IDPrefix { public static let prefix = "base_" }
public enum BuildIDPrefix: IDPrefix { public static let prefix = "build_" }
public enum CustomImageIDPrefix: IDPrefix { public static let prefix = "cimg_" }
public enum MemoryLinkIDPrefix: IDPrefix { public static let prefix = "mlink_" }
public enum MemoryProposalIDPrefix: IDPrefix { public static let prefix = "mprop_" }

/// An id of the form prefix + ULID, such as `run_01J...`.
public struct PrefixedID<Prefix: IDPrefix>: Sendable, Hashable, Comparable, Codable,
    CustomStringConvertible
{
    public let rawValue: String

    public init(ulid: ULID) {
        self.rawValue = Prefix.prefix + ulid.string
    }

    public init(generator: ULIDGenerator) {
        self.init(ulid: generator.next())
    }

    public init?(rawValue: String) {
        guard rawValue.hasPrefix(Prefix.prefix),
            ULID(string: String(rawValue.dropFirst(Prefix.prefix.count))) != nil
        else { return nil }
        self.rawValue = rawValue
    }

    public var ulid: ULID {
        // The initialisers guarantee a valid suffix.
        ULID(string: String(rawValue.dropFirst(Prefix.prefix.count))) ?? ULID(value: 0)
    }

    public var description: String { rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let parsed = Self(rawValue: text) else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Not a \(Prefix.prefix) id: \(text)"))
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public typealias RunID = PrefixedID<RunIDPrefix>
public typealias ImageID = PrefixedID<ImageIDPrefix>
public typealias BaseImageID = PrefixedID<BaseImageIDPrefix>
/// An image build id: `build_` plus a ULID (ruling Q13).
public typealias BuildID = PrefixedID<BuildIDPrefix>
/// A custom image id: `cimg_` plus a ULID. A custom image is the one a person prepares by hand
/// in a session VM; the app calls it a "golden image" (premium plan, phase E, 1.1).
public typealias CustomImageID = PrefixedID<CustomImageIDPrefix>
/// A memory link id: `mlink_` plus a ULID (design C72). A link owns one notebook.
public typealias MemoryLinkID = PrefixedID<MemoryLinkIDPrefix>
/// A memory proposal id: `mprop_` plus a ULID (design C72).
public typealias MemoryProposalID = PrefixedID<MemoryProposalIDPrefix>

/// A VM id such as `vm-018`: `vm-` and a decimal counter of at least three digits (ruling Q13).
/// The counter comes from the database and a number is never used twice.
public struct VMID: Sendable, Hashable, Comparable, Codable, CustomStringConvertible,
    ExpressibleByStringLiteral
{
    public static let prefix = "vm-"

    public let rawValue: String

    /// Wraps text as it is, so a stored row is read back whatever it holds. Use `init?(number:)`
    /// to make a new id and `number` to check that an id has the right form.
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    /// The id for counter value `number`, which must be 1 or more. Numbers below 100 are padded
    /// to three digits (`vm-018`); larger ones are written in full (`vm-1000`).
    public init?(number: Int) {
        guard number >= 1 else { return nil }
        let digits = String(number)
        self.rawValue =
            Self.prefix + String(repeating: "0", count: max(0, 3 - digits.count)) + digits
    }

    /// The counter value, or nil when the text is not `vm-` and at least three decimal digits
    /// with no sign and no leading zero beyond the padding.
    public var number: Int? {
        guard rawValue.hasPrefix(Self.prefix) else { return nil }
        let digits = rawValue.dropFirst(Self.prefix.count)
        guard digits.count >= 3, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        if digits.count > 3 && digits.first == "0" { return nil }
        guard let value = Int(digits), value >= 1 else { return nil }
        return value
    }

    public var description: String { rawValue }

    public static func < (lhs: VMID, rhs: VMID) -> Bool {
        switch (lhs.number, rhs.number) {
        case (let left?, let right?): return left < right
        default: return lhs.rawValue < rhs.rawValue
        }
    }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// An image reference: a Golden Image (`img_`), a base image (`base_`), spec 8.9 and 8.2, or a
/// custom image (`cimg_`, premium plan, phase E). A project without its own image section uses
/// the base image itself, a build VM boots from a clone of the base image, and a run may boot
/// a custom image, so all three prefixes occur in one column.
public enum AnyImageID: Sendable, Hashable, Codable, CustomStringConvertible {
    case golden(ImageID)
    case base(BaseImageID)
    case custom(CustomImageID)

    public init?(rawValue: String) {
        if let id = ImageID(rawValue: rawValue) {
            self = .golden(id)
        } else if let id = BaseImageID(rawValue: rawValue) {
            self = .base(id)
        } else if let id = CustomImageID(rawValue: rawValue) {
            self = .custom(id)
        } else {
            return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .golden(let id): return id.rawValue
        case .base(let id): return id.rawValue
        case .custom(let id): return id.rawValue
        }
    }

    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let parsed = Self(rawValue: text) else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Not an img_, base_ or cimg_ id: \(text)"))
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
