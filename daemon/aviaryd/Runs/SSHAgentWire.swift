import CryptoKit
import Foundation

// The SSH agent messages (RFC draft-miller-ssh-agent) the relay reads and
// writes. Pure and strict: every length is checked against the bytes left and trailing bytes
// are refused, because the input comes from the agent's side of the VM.

enum SSHAgentWire {
    static let failure: UInt8 = 5
    static let requestIdentities: UInt8 = 11
    static let identitiesAnswer: UInt8 = 12
    static let signRequest: UInt8 = 13
    static let signResponse: UInt8 = 14

    static let maxKeys = 64
    static let maxBlobBytes = 64 * 1024
    static let maxCommentBytes = 4 * 1024
    /// The longest user name of a sign-in, in bytes.
    static let maxUserBytes = 64
    /// The flags of a sign request: RSA with SHA-256 and with SHA-512.
    static let rsaSHA256: UInt32 = 2
    static let rsaSHA512: UInt32 = 4

    struct Identity: Sendable, Equatable {
        var blob: [UInt8]
        var comment: [UInt8]
    }

    /// The fields of a sign request.
    struct SignRequest: Sendable, Equatable {
        var blob: [UInt8]
        var data: [UInt8]
        var flags: UInt32
    }

    /// Reads big-endian numbers and SSH strings, never past the end.
    struct Reader {
        private let bytes: [UInt8]
        private var index = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        var isAtEnd: Bool { index == bytes.count }

        mutating func byte() -> UInt8? {
            guard index < bytes.count else { return nil }
            defer { index += 1 }
            return bytes[index]
        }

        mutating func uint32() -> UInt32? {
            guard bytes.count - index >= 4 else { return nil }
            var value: UInt32 = 0
            for offset in 0..<4 { value = value << 8 | UInt32(bytes[index + offset]) }
            index += 4
            return value
        }

        mutating func string(limit: Int) -> [UInt8]? {
            guard let length = uint32(), length <= limit, Int(length) <= bytes.count - index
            else { return nil }
            defer { index += Int(length) }
            return Array(bytes[index..<index + Int(length)])
        }
    }

    static func string(_ bytes: [UInt8]) -> [UInt8] {
        uint32(UInt32(bytes.count)) + bytes
    }

    static func uint32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) }
    }

    /// True for exactly the list request, which has no body.
    static func isListRequest(_ message: [UInt8]) -> Bool { message == [requestIdentities] }

    static func parseSignRequest(_ message: [UInt8]) -> SignRequest? {
        var reader = Reader(message)
        guard reader.byte() == signRequest,
            let blob = reader.string(limit: maxBlobBytes),
            let data = reader.string(limit: message.count),
            let flags = reader.uint32(), reader.isAtEnd
        else { return nil }
        return SignRequest(blob: blob, data: data, flags: flags)
    }

    static func signRequestMessage(_ request: SignRequest) -> [UInt8] {
        [signRequest] + string(request.blob) + string(request.data) + uint32(request.flags)
    }

    static func parseIdentities(_ message: [UInt8]) -> [Identity]? {
        var reader = Reader(message)
        guard reader.byte() == identitiesAnswer, let count = reader.uint32(), count <= maxKeys
        else { return nil }
        var identities: [Identity] = []
        for _ in 0..<count {
            guard let blob = reader.string(limit: maxBlobBytes),
                let comment = reader.string(limit: maxCommentBytes)
            else { return nil }
            identities.append(Identity(blob: blob, comment: comment))
        }
        return reader.isAtEnd ? identities : nil
    }

    static func identitiesMessage(_ identities: [Identity]) -> [UInt8] {
        var message = [identitiesAnswer] + uint32(UInt32(identities.count))
        for identity in identities {
            message += string(identity.blob) + string(identity.comment)
        }
        return message
    }

    /// True for a signature answer: type 14 with one string and nothing after it.
    static func isSignResponse(_ message: [UInt8]) -> Bool {
        var reader = Reader(message)
        guard reader.byte() == signResponse, let signature = reader.string(limit: maxBlobBytes)
        else { return false }
        return !signature.isEmpty && reader.isAtEnd
    }

    /// The type a key blob names in its first string, when it is one the relay knows.
    static func keyType(of blob: [UInt8]) -> String? {
        var reader = Reader(blob)
        guard let name = reader.string(limit: 128), !reader.isAtEnd else { return nil }
        let type = String(decoding: name, as: UTF8.self)
        return knownKeyTypes.contains(type) ? type : nil
    }

    private static let certificateSuffix = "-cert-v01@openssh.com"

    private static let knownKeyTypes: Set<String> = {
        var types: Set<String> = [
            "ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384",
            "ecdsa-sha2-nistp521", "sk-ssh-ed25519@openssh.com",
            "sk-ecdsa-sha2-nistp256@openssh.com",
        ]
        for type in Array(types) {
            var base = type
            if base.hasSuffix("@openssh.com") { base.removeLast("@openssh.com".count) }
            types.insert(base + certificateSuffix)
        }
        return types
    }()

    /// The one signature algorithm a sign-in may name for a key of `type` with `flags`, or nil
    /// when the two don't fit. RSA with no flags is SHA-1 and is refused.
    static func algorithm(for type: String, flags: UInt32) -> String? {
        let isCertificate = type.hasSuffix(certificateSuffix)
        if type == "ssh-rsa" || type == "ssh-rsa" + certificateSuffix {
            let suffix = isCertificate ? certificateSuffix : ""
            return switch flags {
            case rsaSHA256: "rsa-sha2-256" + suffix
            case rsaSHA512: "rsa-sha2-512" + suffix
            default: nil
            }
        }
        return flags == 0 ? type : nil
    }

    /// What a sign-in says about itself.
    struct SignIn: Sendable, Equatable {
        var user: String
        /// The exchange hash of the connection the signature is for.
        var sessionID: [UInt8]
        /// The server's host key, only with `publickey-hostbound-v00@openssh.com`.
        var hostKey: [UInt8]?
    }

    static func signInUser(data: [UInt8], blob: [UInt8], flags: UInt32) -> String? {
        signIn(data: data, blob: blob, flags: flags)?.user
    }

    /// The sign-in when `data` is exactly an SSH sign-in of the key `blob` with an algorithm
    /// that fits the key and the flags; nil for anything else, such as a signed commit.
    static func signIn(data: [UInt8], blob: [UInt8], flags: UInt32) -> SignIn? {
        guard let type = keyType(of: blob), let algorithm = algorithm(for: type, flags: flags)
        else { return nil }
        var reader = Reader(data)
        guard let session = reader.string(limit: 64), session.count >= 16, reader.byte() == 50,
            let user = reader.string(limit: maxUserBytes), !user.isEmpty,
            // Printable ASCII without a space, so the name cannot change what the dialog says.
            user.allSatisfy({ $0 > 0x20 && $0 < 0x7F }),
            reader.string(limit: 32) == Array("ssh-connection".utf8),
            let method = reader.string(limit: 64)
        else { return nil }
        let hostBound = method == Array("publickey-hostbound-v00@openssh.com".utf8)
        guard hostBound || method == Array("publickey".utf8), reader.byte() == 1,
            reader.string(limit: 64) == Array(algorithm.utf8),
            reader.string(limit: maxBlobBytes) == blob
        else { return nil }
        var hostKey: [UInt8]?
        if hostBound {
            guard let host = reader.string(limit: maxBlobBytes), !host.isEmpty else { return nil }
            hostKey = host
        }
        guard reader.isAtEnd else { return nil }
        return SignIn(
            user: String(decoding: user, as: UTF8.self), sessionID: session, hostKey: hostKey)
    }

    /// The fingerprint as OpenSSH prints it: `SHA256:` and base64 without padding.
    static func fingerprint(_ blob: [UInt8]) -> String {
        var text = Data(SHA256.hash(data: Data(blob))).base64EncodedString()
        while text.hasSuffix("=") { text.removeLast() }
        return "SHA256:" + text
    }
}
