import AviaryKit
import Foundation
import LocalAuthentication
import Security
import Synchronization

// Premium plan ruling G5: a sign-in way that links to a Keychain item another program keeps on
// this Mac (today only Claude Code's `Claude Code-credentials`), instead of a copy. Aviary keeps
// no secret for the way: the slot holds only `HostKeychainLink.markerText`, the fact that the
// way is chosen. The daemon reads the item when the way is chosen and when a run starts. Only
// the token and its expiry are taken from the item's JSON. Every other field (above all
// `refreshToken`, whose use would change the program's own sign-in) is skipped byte by byte and
// never becomes a value, and the item's bytes are wiped once parsed.

/// A Keychain item a way may link to, and the two fields read from its JSON secret.
public struct HostKeychainSource: Sendable, Equatable {
    /// The program that keeps the item, as the person knows it.
    public let program: String
    public let service: String
    /// Object keys from the top of the JSON down to the token, a string.
    public let tokenPath: [String]
    /// Object keys down to the expiry, a number of milliseconds since 1970.
    public let expiresAtPath: [String]

    public init(program: String, service: String, tokenPath: [String], expiresAtPath: [String]) {
        self.program = program
        self.service = service
        self.tokenPath = tokenPath
        self.expiresAtPath = expiresAtPath
    }

    /// The only items the daemon reads. The definition loader holds the same list
    /// (`AgentDefinition.allowedHostKeychainItems`); both refuse anything else.
    public static let allowed: [HostKeychainSource] = [
        HostKeychainSource(
            program: "Claude Code", service: "Claude Code-credentials",
            tokenPath: ["claudeAiOauth", "accessToken"],
            expiresAtPath: ["claudeAiOauth", "expiresAt"])
    ]

    /// The allowed entry with this service and these paths, nil when there is none.
    public static func allowed(
        service: String, tokenPath: [String], expiresAtPath: [String]
    ) -> HostKeychainSource? {
        allowed.first {
            $0.service == service && $0.tokenPath == tokenPath && $0.expiresAtPath == expiresAtPath
        }
    }
}

/// Bytes read from the Keychain, wiped when the last reference goes away. Not printable, not
/// Codable, not comparable.
public final class WipedBytes: @unchecked Sendable {
    // Immutable after init, so sharing between threads is safe.
    private let storage: UnsafeMutableRawBufferPointer

    public init<Bytes: Collection>(copying bytes: Bytes) where Bytes.Element == UInt8 {
        storage = UnsafeMutableRawBufferPointer.allocate(
            byteCount: max(bytes.count, 1), alignment: 1)
        storage.initializeMemory(as: UInt8.self, repeating: 0)
        _ = UnsafeMutableRawBufferPointer(rebasing: storage[0..<bytes.count]).initializeMemory(
            as: UInt8.self, from: bytes)
        count = bytes.count
    }

    /// The length in bytes.
    public let count: Int

    deinit {
        wipe()
        storage.deallocate()
    }

    /// Sets every byte to zero now. The parse calls it as soon as it is done, so the item's
    /// bytes do not wait for the last reference to go.
    public func wipe() {
        if let base = storage.baseAddress {
            _ = memset_s(base, storage.count, 0, storage.count)
        }
    }

    /// Lends the bytes to `body`. The pointer must not escape.
    public func withBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(rebasing: storage[0..<count]))
    }
}

extension WipedBytes: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { Secret.redacted }
    public var debugDescription: String { Secret.redacted }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}

/// Why the raw item could not be read.
public enum HostKeychainReadFailure: Error, Sendable, Equatable {
    /// No such item: the program is not signed in.
    case notFound
    /// macOS refused (the person said no, the Keychain is locked, or another status).
    case refused
    /// This daemon does not read items of this Mac (a daemon on a test folder; see
    /// `KeychainScope.readsHostSignIn`).
    case unavailable
}

/// Whether macOS may ask the person while the item is read.
public enum HostKeychainReadMode: Sendable, Equatable {
    /// A run start: nobody may be looking, so macOS must not show a prompt. A read that needs
    /// one fails.
    case withoutPrompt
    /// The person chooses the way now and can answer macOS's prompt.
    case mayPrompt
}

/// Reads the secret of a generic password item. Only `SecurityHostKeychainReader` calls the
/// Keychain; tests use a fake.
public protocol HostKeychainReading: Sendable {
    func readItem(service: String, mode: HostKeychainReadMode) throws(HostKeychainReadFailure)
        -> WipedBytes
}

/// The product reader: `SecItemCopyMatching` for one generic password of `service`, in the
/// login keychain, of the daemon's user. Tests inject the Keychain call; none reaches the
/// Keychain.
public struct SecurityHostKeychainReader: HostKeychainReading {
    public typealias CopyMatching =
        @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus

    private let copyMatching: CopyMatching
    private let loginKeychain: @Sendable () -> AnyObject?
    private let account: @Sendable () -> String

    public init() {
        self.init(
            copyMatching: { SecItemCopyMatching($0, $1) },
            loginKeychain: { (LoginKeychain() as any LoginKeychainOpening).open() },
            account: { NSUserName() })
    }

    init(
        copyMatching: @escaping CopyMatching, loginKeychain: @escaping @Sendable () -> AnyObject?,
        account: @escaping @Sendable () -> String
    ) {
        self.copyMatching = copyMatching
        self.loginKeychain = loginKeychain
        self.account = account
    }

    static func query(
        service: String, account: String, keychain: AnyObject, mode: HostKeychainReadMode
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchSearchList as String: [keychain],
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if mode == .withoutPrompt {
            // kSecUseAuthenticationUI is deprecated; this is its replacement.
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        return query
    }

    public func readItem(service: String, mode: HostKeychainReadMode)
        throws(HostKeychainReadFailure) -> WipedBytes
    {
        // Never a service outside the allow-list, whatever the caller passes.
        guard HostKeychainSource.allowed.contains(where: { $0.service == service }) else {
            throw .refused
        }
        let user = account()
        guard !user.isEmpty, let keychain = loginKeychain() else { throw .refused }
        var result: CFTypeRef?
        let query = Self.query(service: service, account: user, keychain: keychain, mode: mode)
        let status = copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { throw .notFound }
        guard status == errSecSuccess, let data = result as? Data else { throw .refused }
        // Security's CFData cannot be wiped; only this copy is, after the parse.
        return WipedBytes(copying: data)
    }
}

/// Opens the login keychain of the daemon's user. The SecKeychain calls are deprecated with no
/// replacement for a search list; the protocol keeps the warning inside this type.
protocol LoginKeychainOpening {
    func open() -> AnyObject?
}

private struct LoginKeychain: LoginKeychainOpening {
    @available(macOS, deprecated: 10.10)
    func open() -> AnyObject? {
        guard let home = NSHomeDirectoryForUser(NSUserName()) else { return nil }
        var keychain: SecKeychain?
        let path = home + "/Library/Keychains/login.keychain-db"
        guard SecKeychainOpen(path, &keychain) == errSecSuccess else { return nil }
        return keychain
    }
}

/// The reader of a daemon that may not read items of this Mac: a daemon on any root but the real
/// root and the exact preview root (`KeychainScope.readsHostSignIn`, C63).
public struct RefusingHostKeychainReader: HostKeychainReading {
    public init() {}

    public func readItem(service: String, mode: HostKeychainReadMode)
        throws(HostKeychainReadFailure) -> WipedBytes
    {
        throw .unavailable
    }
}

/// The token read from a linked item, for one run start. Held in memory only.
public struct HostKeychainToken: Sendable {
    public let secret: Secret
    public let expiresAt: Date
}

/// The links of the daemon: reads a linked item, keeps the last failure of each slot as a note
/// for `signInWays`, and never keeps a token.
public final class HostKeychainLinks: Sendable {
    private let reader: any HostKeychainReading
    private let now: @Sendable () -> Date
    private let notes = Mutex<[String: String]>([:])

    public init(reader: any HostKeychainReading, now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.now = now
    }

    /// Links that read nothing: the default wherever no real reader is passed.
    public static func refusing() -> HostKeychainLinks {
        HostKeychainLinks(reader: RefusingHostKeychainReader())
    }

    /// Reads the token of `source` for `slot`. A failure is one plain sentence (see
    /// `HostKeychainLink`) and becomes the slot's note; a success clears the note.
    public func read(
        _ source: HostKeychainSource, tokenPrefix: String, slot: String, mode: HostKeychainReadMode
    ) throws(AviaryError) -> HostKeychainToken {
        do throws(AviaryError) {
            let token = try HostKeychainLink.read(
                source, tokenPrefix: tokenPrefix, reader: reader, mode: mode, now: now())
            notes.withLock { $0[slot] = nil }
            return token
        } catch {
            notes.withLock { $0[slot] = error.message }
            throw error
        }
    }

    /// The sentence of the last failed read of `slot`, nil when the last read worked or none ran.
    public func note(slot: String) -> String? {
        notes.withLock { $0[slot] }
    }
}

/// The parse of a linked item and its plain sentences.
public enum HostKeychainLink {
    /// What the slot of a link way holds instead of a secret: the fact that the way is chosen.
    public static let markerText = "aviary-link:host-keychain"

    public static func marker() throws -> Secret {
        try Secret(text: markerText)
    }

    public static func isMarker(_ secret: Secret) -> Bool {
        guard let marker = try? marker() else { return false }
        return secret.constantTimeEquals(marker)
    }

    // MARK: Sentences

    public static func notSignedIn(_ source: HostKeychainSource) -> AviaryError {
        AviaryError(.credentialMissing, message: "\(source.program) is not signed in on this Mac.")
    }

    public static func refused(_ source: HostKeychainSource) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "macOS did not let Aviary read the \(source.program) sign-in of this Mac.")
    }

    /// A read without a prompt (a run start) that macOS refused.
    public static func refusedWithoutPrompt(_ source: HostKeychainSource) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "macOS did not let Aviary read the \(source.program) sign-in. Choose the "
                + "way again in Settings or with aviary sign-in.")
    }

    public static func unavailable(_ source: HostKeychainSource) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "This Aviary uses a test folder, so it does not read the \(source.program) "
                + "sign-in of this Mac. Sign in with a token instead: aviary sign-in.")
    }

    public static func malformed(_ source: HostKeychainSource) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The \(source.program) sign-in of this Mac is not in a form Aviary can read.")
    }

    public static func wrongPrefix(_ source: HostKeychainSource) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The \(source.program) sign-in of this Mac does not hold the kind of token "
                + "this way needs.")
    }

    public static func expired(_ source: HostKeychainSource) -> AviaryError {
        AviaryError(
            .credentialMissing,
            message: "Open \(source.program) on this Mac once, then try again.")
    }

    public static func notAllowed() -> AviaryError {
        AviaryError(.configInvalid, message: "Aviary does not read this Keychain item.")
    }

    // MARK: Read and parse

    /// The largest item parsed. Claude Code's item is well under 1 KiB.
    public static let maximumItemBytes = 64 * 1024
    /// The least time a token must still have, in seconds.
    public static let minimumLifetime: TimeInterval = 5 * 60

    /// Reads and parses the item of `source`. Refuses a source outside the allow-list before
    /// any read.
    static func read(
        _ source: HostKeychainSource, tokenPrefix: String, reader: any HostKeychainReading,
        mode: HostKeychainReadMode, now: Date
    ) throws(AviaryError) -> HostKeychainToken {
        guard HostKeychainSource.allowed.contains(source) else { throw notAllowed() }
        let bytes: WipedBytes
        do {
            bytes = try reader.readItem(service: source.service, mode: mode)
        } catch {
            switch error {
            case .notFound: throw notSignedIn(source)
            case .refused:
                throw mode == .withoutPrompt ? refusedWithoutPrompt(source) : refused(source)
            case .unavailable: throw unavailable(source)
            }
        }
        // The item's bytes are zeroed as soon as the parse is done, whatever its outcome.
        defer { bytes.wipe() }
        guard bytes.count <= maximumItemBytes else { throw malformed(source) }
        let parsed = bytes.withBytes { raw -> Result<HostKeychainToken, AviaryError> in
            do throws(AviaryError) {
                return .success(
                    try parse(raw, source: source, tokenPrefix: tokenPrefix, now: now))
            } catch {
                return .failure(error)
            }
        }
        return try parsed.get()
    }

    /// Takes the token and the expiry from the JSON in `raw`. Every other value is skipped
    /// without being copied. The errors never hold a byte of `raw`.
    public static func parse(
        _ raw: UnsafeRawBufferPointer, source: HostKeychainSource, tokenPrefix: String, now: Date
    ) throws(AviaryError) -> HostKeychainToken {
        var scanner = JSONFieldScanner(raw)
        guard let tokenRange = scanner.find(source.tokenPath),
            let expiryRange = scanner.find(source.expiresAtPath),
            let token = JSONFieldScanner.stringContent(raw, tokenRange),
            let expiresAtMilliseconds = JSONFieldScanner.integer(raw, expiryRange)
        else { throw malformed(source) }
        let prefix = Array(tokenPrefix.utf8)
        guard token.count > prefix.count,
            Array(raw[token.lowerBound..<(token.lowerBound + prefix.count)]) == prefix
        else { throw wrongPrefix(source) }
        let expiresAt = Date(timeIntervalSince1970: Double(expiresAtMilliseconds) / 1000)
        // A token that ends within `minimumLifetime` would fail early in the run.
        guard expiresAt > now.addingTimeInterval(minimumLifetime) else { throw expired(source) }
        let secret: Secret
        do {
            secret = try Secret(bytes: raw[token])
        } catch {
            throw malformed(source)
        }
        return HostKeychainToken(secret: secret, expiresAt: expiresAt)
    }
}

/// Finds one value in JSON text by a path of object keys, without making a value of anything it
/// passes. Gives byte ranges only. Nil for text that is not JSON of the expected shape.
struct JSONFieldScanner {
    private let bytes: UnsafeRawBufferPointer
    private var index = 0
    /// The deepest nesting accepted.
    static let maximumDepth = 32

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    /// The range of the value at `path`, from the start of the text. Nil when the text is not a
    /// JSON object, the path is not there, or a key repeats on the way.
    mutating func find(_ path: [String]) -> Range<Int>? {
        guard !path.isEmpty else { return nil }
        index = 0
        skipSpace()
        let found = member(path[...], depth: 0)
        // Nothing but space may follow the top object.
        skipSpace()
        return index == bytes.count ? found : nil
    }

    /// In the object at `index`, the value of `path.first`, recursively. Reads the whole object
    /// so a repeated key or broken text after the match is still refused.
    private mutating func member(_ path: ArraySlice<String>, depth: Int) -> Range<Int>? {
        guard depth < Self.maximumDepth, peek == UInt8(ascii: "{") else { return nil }
        index += 1
        let wanted = Array(path.first!.utf8)
        var result: Range<Int>?
        var seen = false
        skipSpace()
        if peek == UInt8(ascii: "}") {
            index += 1
            return nil
        }
        while true {
            skipSpace()
            guard let key = objectKey() else { return nil }
            skipSpace()
            guard peek == UInt8(ascii: ":") else { return nil }
            index += 1
            skipSpace()
            if Array(bytes[key]) == wanted {
                guard !seen else { return nil }
                seen = true
                if path.count == 1 {
                    let start = index
                    guard skipValue(depth: depth + 1) else { return nil }
                    result = start..<index
                } else {
                    guard let inner = member(path.dropFirst(), depth: depth + 1) else {
                        return nil
                    }
                    result = inner
                }
            } else {
                guard skipValue(depth: depth + 1) else { return nil }
            }
            skipSpace()
            if peek == UInt8(ascii: ",") {
                index += 1
                continue
            }
            guard peek == UInt8(ascii: "}") else { return nil }
            index += 1
            return result
        }
    }

    private var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func skipSpace() {
        while let byte = peek,
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        {
            index += 1
        }
    }

    /// The content range of the string at `index` (without the quotes), moving past it.
    private mutating func string() -> Range<Int>? {
        guard peek == UInt8(ascii: "\"") else { return nil }
        index += 1
        let start = index
        while let byte = peek {
            if byte == UInt8(ascii: "\\") {
                index += 2
            } else if byte == UInt8(ascii: "\"") {
                let range = start..<index
                index += 1
                return range
            } else if byte < 0x20 {
                return nil
            } else {
                index += 1
            }
        }
        return nil
    }

    /// An object key: a string without any escape. An escaped key could spell a wanted key
    /// (`"accessToken"`) that the byte compare would miss, so the item is refused.
    private mutating func objectKey() -> Range<Int>? {
        guard let key = string(), !bytes[key].contains(UInt8(ascii: "\\")) else { return nil }
        return key
    }

    private mutating func skipValue(depth: Int) -> Bool {
        guard depth < Self.maximumDepth, let byte = peek else { return false }
        switch byte {
        case UInt8(ascii: "\""):
            return string() != nil
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            let close = byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
            index += 1
            skipSpace()
            if peek == close {
                index += 1
                return true
            }
            while true {
                skipSpace()
                if byte == UInt8(ascii: "{") {
                    guard objectKey() != nil else { return false }
                    skipSpace()
                    guard peek == UInt8(ascii: ":") else { return false }
                    index += 1
                    skipSpace()
                }
                guard skipValue(depth: depth + 1) else { return false }
                skipSpace()
                if peek == UInt8(ascii: ",") {
                    index += 1
                    continue
                }
                guard peek == close else { return false }
                index += 1
                return true
            }
        default:
            // A number, true, false or null.
            let start = index
            while let next = peek, Self.isBareByte(next) { index += 1 }
            return index > start
        }
    }

    private static func isBareByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+")
            || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "E")
    }

    /// The content of a JSON string value in `range`, when it has no escape. Nil otherwise.
    static func stringContent(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>) -> Range<Int>? {
        guard range.count >= 2, bytes[range.lowerBound] == UInt8(ascii: "\""),
            bytes[range.upperBound - 1] == UInt8(ascii: "\"")
        else { return nil }
        let content = (range.lowerBound + 1)..<(range.upperBound - 1)
        guard !bytes[content].contains(UInt8(ascii: "\\")) else { return nil }
        return content
    }

    /// A whole number of 1 to 15 digits in `range`, nil for anything else.
    static func integer(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>) -> Int64? {
        guard (1...15).contains(range.count) else { return nil }
        var value: Int64 = 0
        for byte in bytes[range] {
            guard byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int64(byte - UInt8(ascii: "0"))
        }
        return value
    }
}
