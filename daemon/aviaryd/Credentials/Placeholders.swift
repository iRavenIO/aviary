import AviaryKit
import Foundation
import Security

/// Placeholders (spec 7.7, 10.6; ruling G6). The VM holds `<prefix><slot>_<hex>`; only
/// `av-injector` swaps it for the secret. A placeholder is worth nothing outside the injector,
/// so it is not a `Secret`, but it is unique per run and slot.
public enum Placeholder {
    /// The prefix a slot shows to the agent by default (ruling G6).
    public static let defaultPrefix = "avx_ph_"
    /// Random hex digits at the end (spec 7.7: 16 random hex digits).
    public static let randomHexDigits = 16
    /// Spec is silent: separator between slot and random part, and the prefix limits.
    public static let separator = "_"
    public static let maximumPrefixLength = 32
    /// Total length for `prefix` and `slot`: fixed for a given prefix and slot.
    public static func length(prefix: String, slot: SlotName) -> Int {
        prefix.utf8.count + slot.rawValue.utf8.count + separator.utf8.count + randomHexDigits
    }

    /// A prefix is 1 to `maximumPrefixLength` of `A-Z a-z 0-9 _ -`.
    public static func isValidPrefix(_ prefix: String) -> Bool {
        let bytes = Array(prefix.utf8)
        return !bytes.isEmpty && bytes.count <= maximumPrefixLength
            && bytes.allSatisfy {
                ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z"))
                    || ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z"))
                    || ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                    || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
            }
    }

    /// Random bytes from the system generator.
    public static func systemRandom(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw AviaryError(
                .internal, message: "The system random generator failed (status \(status)).")
        }
        return bytes
    }

    /// Whether `text` holds any of `placeholders` anywhere.
    public static func contains(
        _ text: some StringProtocol, anyOf placeholders: some Sequence<String>
    )
        -> Bool
    {
        let haystack = Array(text.utf8)
        return placeholders.contains { needle in
            let bytes = Array(needle.utf8)
            guard !bytes.isEmpty, bytes.count <= haystack.count else { return false }
            for start in 0...(haystack.count - bytes.count)
            where haystack[start..<(start + bytes.count)].elementsEqual(bytes) {
                return true
            }
            return false
        }
    }
}

/// Mints and remembers the placeholders of every live run. One per daemon.
public final class PlaceholderMinter: @unchecked Sendable {
    /// Spec is silent: how often to draw again after a collision. Starting value (G17).
    public static let maximumAttempts = 8
    /// Spec is silent: run id limits. Starting value (G17).
    public static let maximumRunIDLength = 128

    private let lock = NSLock()
    private var runs: [String: [SlotName: String]] = [:]
    private let random: @Sendable (Int) throws -> [UInt8]

    /// `random` is the system generator in the product; tests may replace it.
    public init(random: @escaping @Sendable (Int) throws -> [UInt8] = Placeholder.systemRandom) {
        self.random = random
    }

    /// A new placeholder for `slot` in `run`. Refuses a second one for the same run and slot,
    /// and never returns a value another live run or slot holds.
    public func mint(run: String, slot: SlotName, prefix: String = Placeholder.defaultPrefix)
        throws -> String
    {
        try Self.validate(run: run)
        guard Placeholder.isValidPrefix(prefix) else {
            throw AviaryError(
                .invalidState,
                message:
                    "A placeholder prefix has 1 to \(Placeholder.maximumPrefixLength) letters, "
                    + "digits, underscores or hyphens.")
        }
        return try lock.withLock {
            if runs[run]?[slot] != nil {
                throw AviaryError(
                    .conflict, message: "The run already has a placeholder for slot \(slot).")
            }
            let live = Set(runs.values.flatMap(\.values))
            for _ in 0..<Self.maximumAttempts {
                let bytes = try random(Placeholder.randomHexDigits / 2)
                guard bytes.count == Placeholder.randomHexDigits / 2 else {
                    throw AviaryError(
                        .internal, message: "The random generator gave too few bytes.")
                }
                let hex = bytes.map { String(format: "%02x", $0) }.joined()
                let value = prefix + slot.rawValue + Placeholder.separator + hex
                if !live.contains(value) {
                    runs[run, default: [:]][slot] = value
                    return value
                }
            }
            throw AviaryError(.internal, message: "No unique placeholder could be made.")
        }
    }

    /// The placeholders of `run`, by slot.
    public func placeholders(run: String) -> [SlotName: String] {
        lock.withLock { runs[run] ?? [:] }
    }

    /// Whether `text` holds any placeholder of `run`.
    public func holdsPlaceholder(of run: String, in text: some StringProtocol) -> Bool {
        Placeholder.contains(text, anyOf: placeholders(run: run).values)
    }

    /// Forgets the placeholders of `run`, at run end.
    public func release(run: String) {
        lock.withLock { _ = runs.removeValue(forKey: run) }
    }

    private static func validate(run: String) throws {
        let bytes = Array(run.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumRunIDLength,
            bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F })
        else {
            throw AviaryError(
                .invalidState,
                message: "A run id has 1 to \(maximumRunIDLength) printable ASCII characters.")
        }
    }
}
