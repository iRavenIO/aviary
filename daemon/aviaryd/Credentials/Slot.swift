import AviaryKit
import Foundation

/// A credential slot name (`credential`, schema `identifier`). Checked before any use:
/// a Keychain service name, a SQL argument or a placeholder.
public struct SlotName: Sendable, Hashable, CustomStringConvertible {
    /// A length limit. Starting value.
    public static let maximumLength = 64

    public let rawValue: String

    /// Accepts `^[a-z0-9][a-z0-9-]*$` (schemas/defs-v1.schema.json `identifier`) up to
    /// `maximumLength` characters. The error text never repeats the rejected value, since a
    /// mistyped secret could land here.
    public init(_ rawValue: String) throws {
        guard Self.isValid(rawValue) else {
            throw AviaryError(
                .invalidState,
                message:
                    "A credential slot name uses lowercase letters, digits and hyphens, starts "
                    + "with a letter or digit and has at most \(Self.maximumLength) characters.")
        }
        self.rawValue = rawValue
    }

    /// A name of Aviary's own, written in the code.
    init(reserved: String) { rawValue = reserved }

    public static func isValid(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard let first = bytes.first, bytes.count <= maximumLength else { return false }
        guard isLowerAlnum(first) else { return false }
        return bytes.allSatisfy { isLowerAlnum($0) || $0 == UInt8(ascii: "-") }
    }

    private static func isLowerAlnum(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
    }

    public var description: String { rawValue }
}

/// How `av-injector` puts the secret on a request.
public enum CredentialKind: Sendable, Equatable {
    /// A header whose value is `format` with `{secret}` replaced, for example
    /// `x-api-key: {secret}` or `authorization: Bearer {secret}`. The format is
    /// `<prefix>{secret}`: the wire form carries only a prefix.
    case header(name: String, format: String)
    /// HTTP basic auth for git over HTTPS; the secret is the password field.
    case basicAuth

    /// The marker in `format` that the secret replaces.
    public static let secretMarker = "{secret}"

    /// The longest header name accepted. Starting value.
    public static let maximumFieldLength = 256

    /// The longest text before `{secret}` in a format, in bytes. The wire limit of the gateway
    /// (`wire/limits.go`), so every stored format has a faithful wire form.
    public static let maximumPrefixLength = 32

    // The `credentials` table has no kind column. Migration 2 adds one
    // (`kind`); basic auth is still stored as this header and format, and a header kind may not
    // use them.
    static let basicHeader = "authorization"
    static let basicFormat = "Basic {secret}"

    /// The value of the `kind` column (Migration 2) and of the wire kind.
    public var name: String {
        switch self {
        case .header: return "header"
        case .basicAuth: return "basic"
        }
    }

    /// The text before `{secret}` in the format of a header kind, such as `Bearer `; empty for
    /// basic auth. What `av-injector` puts before the secret (`GatewayCredential.prefix`).
    public var formatPrefix: String {
        switch self {
        case .header(_, let format):
            return String(format.dropLast(Self.secretMarker.count))
        case .basicAuth: return ""
        }
    }

    /// The `header` and `format` columns for this kind. The header name is stored in lower
    /// case, the only form the wire accepts.
    var columns: (header: String, format: String) {
        switch self {
        case .header(let name, let format): return (Self.lowercased(name), format)
        case .basicAuth: return (Self.basicHeader, Self.basicFormat)
        }
    }

    /// The kind stored in `header` and `format`.
    static func fromColumns(header: String, format: String) -> CredentialKind {
        if header.caseInsensitiveCompare(basicHeader) == .orderedSame, format == basicFormat {
            return .basicAuth
        }
        return .header(name: header, format: format)
    }

    /// The kind stored in `kind`, `header` and `format` (Migration 2). A `kind` the column check
    /// does not allow is refused rather than guessed.
    static func fromColumns(kind: String, header: String, format: String) throws
        -> CredentialKind
    {
        switch kind {
        case "basic": return .basicAuth
        case "header": return .header(name: header, format: format)
        default:
            throw AviaryError(.internal, message: "A credential row has an unknown kind.")
        }
    }

    /// Refuses a header name that is not an RFC 9110 token, a format that is not
    /// `<prefix>{secret}` with a prefix of at most `maximumPrefixLength` bytes of printable
    /// ASCII (0x20 to 0x7E), and a header kind that spells basic auth. The error text never
    /// repeats the rejected value.
    public func validate() throws {
        guard case .header(let name, let format) = self else { return }
        guard !name.isEmpty, name.utf8.count <= Self.maximumFieldLength,
            name.utf8.allSatisfy(Self.isTokenByte)
        else {
            throw AviaryError(.invalidState, message: "The header name is not a valid token.")
        }
        guard Self.isValidFormat(format) else {
            throw AviaryError(
                .invalidState,
                message:
                    "The header format must be a prefix of at most \(Self.maximumPrefixLength) "
                    + "printable ASCII characters followed by {secret}, with nothing after it.")
        }
        if name.caseInsensitiveCompare(Self.basicHeader) == .orderedSame
            && format.hasPrefix("Basic ")
        {
            throw AviaryError(
                .invalidState, message: "Use the basic auth kind for an Authorization Basic header."
            )
        }
    }

    /// `<prefix>{secret}`: the marker once, at the end, after at most `maximumPrefixLength`
    /// bytes of printable ASCII.
    static func isValidFormat(_ format: String) -> Bool {
        let bytes = Array(format.utf8)
        let marker = Array(secretMarker.utf8)
        guard bytes.count >= marker.count, Array(bytes.suffix(marker.count)) == marker else {
            return false
        }
        let prefix = bytes.dropLast(marker.count)
        guard prefix.count <= maximumPrefixLength,
            prefix.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E })
        else { return false }
        return !String(decoding: prefix, as: UTF8.self).contains(secretMarker)
    }

    /// ASCII lower case. A valid header name is ASCII, so no other letter changes.
    private static func lowercased(_ name: String) -> String {
        String(
            decoding: name.utf8.map {
                ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z")) ? $0 + 32 : $0
            }, as: UTF8.self)
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"):
            return true
        default:
            return Array("!#$%&'*+-.^_`|~".utf8).contains(byte)
        }
    }
}

/// What `list` returns for a slot. Never holds the secret.
public struct CredentialSlot: Sendable, Equatable {
    public let name: SlotName
    public let label: String
    public let kind: CredentialKind
    public let hosts: [String]
    /// The text the slot's placeholder starts with, `avx_ph_` by default.
    public let placeholderPrefix: String
    public let createdAt: EpochMicroseconds
    public let lastUsedAt: EpochMicroseconds?
    /// For a key of the person; nil for a sign-in, which no variable of its own carries.
    public let use: KeyUse?

    public init(
        name: SlotName, label: String, kind: CredentialKind, hosts: [String],
        placeholderPrefix: String = Placeholder.defaultPrefix,
        createdAt: EpochMicroseconds, lastUsedAt: EpochMicroseconds?, use: KeyUse? = nil
    ) {
        self.name = name
        self.label = label
        self.kind = kind
        self.hosts = hosts
        self.placeholderPrefix = placeholderPrefix
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.use = use
    }
}
