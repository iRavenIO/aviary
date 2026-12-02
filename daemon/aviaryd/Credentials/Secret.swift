import AviaryKit
import Foundation

/// A real credential value (spec 7.7, 10.6). It cannot be printed, logged, dumped, encoded with
/// Codable or compared with `==`. The only ways to reach the bytes are `withBytes` and
/// `constantTimeEquals`. The storage is wiped when the last reference goes away.
///
/// Deliberately not `Equatable`, `Hashable`, `Codable`, `Encodable` or `LosslessStringConvertible`.
public final class Secret: @unchecked Sendable {
    /// What every textual form of a secret shows.
    public static let redacted = "<secret>"

    /// The longest secret accepted, in bytes. Spec is silent: a starting value (ruling G17),
    /// far above any API key or OAuth token in use.
    public static let maximumBytes = 16 * 1024

    // Immutable after init, so sharing between threads is safe.
    private let storage: UnsafeMutableBufferPointer<UInt8>

    /// Copies `bytes`. Refuses an empty value, one over `maximumBytes`, and any byte outside
    /// printable ASCII (0x20 to 0x7E), since the value goes into an HTTP header.
    /// Spec is silent: the allowed bytes; the stricter reading keeps CR, LF, NUL and every other
    /// control or non-ASCII byte out of a header.
    public init<Bytes: Collection>(bytes: Bytes) throws where Bytes.Element == UInt8 {
        guard !bytes.isEmpty else {
            throw AviaryError(.invalidState, message: "The credential is empty.")
        }
        guard bytes.count <= Self.maximumBytes else {
            throw AviaryError(
                .invalidState,
                message: "The credential is longer than \(Self.maximumBytes) bytes.")
        }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            throw AviaryError(
                .invalidState,
                message: "The credential holds a character that is not printable ASCII.")
        }
        storage = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: bytes.count)
        _ = storage.initialize(from: bytes)
    }

    /// Copies the UTF-8 bytes of `text`. The same checks as `init(bytes:)`.
    public convenience init(text: String) throws {
        try self.init(bytes: Array(text.utf8))
    }

    deinit {
        if let base = storage.baseAddress {
            _ = memset_s(base, storage.count, 0, storage.count)
        }
        storage.deallocate()
    }

    /// The length in bytes. Not secret.
    public var count: Int { storage.count }

    /// Lends the bytes to `body`. The pointer must not escape.
    public func withBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(storage))
    }

    /// Compares two secrets in time that depends on the longer length only, never on where the
    /// first differing byte is.
    public func constantTimeEquals(_ other: Secret) -> Bool {
        Self.constantTimeEquals(
            UnsafeRawBufferPointer(storage), UnsafeRawBufferPointer(other.storage))
    }

    /// The comparison behind `constantTimeEquals`, for raw bytes.
    public static func constantTimeEquals(
        _ left: UnsafeRawBufferPointer, _ right: UnsafeRawBufferPointer
    ) -> Bool {
        let length = max(left.count, right.count)
        // The lengths are not secret; a length mismatch still walks the longer buffer.
        var difference: UInt8 = left.count == right.count ? 0 : 1
        for index in 0..<length {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= a ^ b
        }
        return difference == 0
    }
}

extension Secret: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { Self.redacted }
    public var debugDescription: String { Self.redacted }
}

extension Secret: CustomReflectable, CustomLeafReflectable {
    /// `dump` and `Mirror` see no children, so the storage never shows.
    public var customMirror: Mirror {
        Mirror(self, children: [], displayStyle: .class)
    }
}
