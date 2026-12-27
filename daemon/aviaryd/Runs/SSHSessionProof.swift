import CryptoKit
import Foundation
import Security

// Which server a session id belongs to. The session id of a sign-in is the
// exchange hash of its connection (RFC 4252, 7), and the server signed it with its host key
// (RFC 4253, 8). av-proxy reports both for each SSH stream it relays. Pure and strict: a type
// that is not listed here, or anything that does not parse, proves nothing.

enum SSHSessionProof {
    static let minRSABits = 2048
    static let maxRSABits = 16384

    /// True when `signature` is a signature over `sessionID` under the host key `hostKey`,
    /// both as SSH blobs.
    static func verifies(sessionID: [UInt8], hostKey: [UInt8], signature: [UInt8]) -> Bool {
        var key = SSHAgentWire.Reader(hostKey)
        var sig = SSHAgentWire.Reader(signature)
        guard let type = key.string(limit: 64), let algorithm = sig.string(limit: 64),
            let value = sig.string(limit: 4 * 1024), sig.isAtEnd
        else { return false }
        switch (String(decoding: type, as: UTF8.self), String(decoding: algorithm, as: UTF8.self)) {
        case ("ssh-ed25519", "ssh-ed25519"):
            guard let point = key.string(limit: 32), point.count == 32, key.isAtEnd,
                value.count == 64,
                let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: point)
            else { return false }
            return publicKey.isValidSignature(value, for: sessionID)
        case (let name, let used) where name == used && name.hasPrefix("ecdsa-sha2-"):
            return ecdsa(name, &key, value, sessionID)
        case ("ssh-rsa", "rsa-sha2-256"):
            return rsa(&key, value, sessionID, .rsaSignatureMessagePKCS1v15SHA256)
        case ("ssh-rsa", "rsa-sha2-512"):
            return rsa(&key, value, sessionID, .rsaSignatureMessagePKCS1v15SHA512)
        default:
            return false
        }
    }

    /// The bytes of a positive mpint without its leading zero; nil for a negative one.
    private static func positive(_ mpint: [UInt8]) -> [UInt8]? {
        guard let first = mpint.first, first < 0x80 else { return nil }
        let trimmed = Array(mpint.drop { $0 == 0 })
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func ecdsa(
        _ type: String, _ key: inout SSHAgentWire.Reader, _ value: [UInt8], _ message: [UInt8]
    ) -> Bool {
        let size: Int
        switch type {
        case "ecdsa-sha2-nistp256": size = 32
        case "ecdsa-sha2-nistp384": size = 48
        case "ecdsa-sha2-nistp521": size = 66
        default: return false
        }
        var numbers = SSHAgentWire.Reader(value)
        guard let curve = key.string(limit: 16),
            Array(type.utf8) == Array("ecdsa-sha2-".utf8) + curve,
            let point = key.string(limit: 1 + 2 * size), key.isAtEnd,
            let r = numbers.string(limit: size + 1).flatMap(positive), r.count <= size,
            let s = numbers.string(limit: size + 1).flatMap(positive), s.count <= size,
            numbers.isAtEnd
        else { return false }
        let raw =
            [UInt8](repeating: 0, count: size - r.count) + r
            + [UInt8](repeating: 0, count: size - s.count) + s
        // Each curve hashes with its own SHA (RFC 5656, 6.2.1).
        switch size {
        case 32:
            guard let publicKey = try? P256.Signing.PublicKey(x963Representation: point),
                let signature = try? P256.Signing.ECDSASignature(rawRepresentation: raw)
            else { return false }
            return publicKey.isValidSignature(signature, for: Data(message))
        case 48:
            guard let publicKey = try? P384.Signing.PublicKey(x963Representation: point),
                let signature = try? P384.Signing.ECDSASignature(rawRepresentation: raw)
            else { return false }
            return publicKey.isValidSignature(signature, for: Data(message))
        default:
            guard let publicKey = try? P521.Signing.PublicKey(x963Representation: point),
                let signature = try? P521.Signing.ECDSASignature(rawRepresentation: raw)
            else { return false }
            return publicKey.isValidSignature(signature, for: Data(message))
        }
    }

    private static func rsa(
        _ key: inout SSHAgentWire.Reader, _ value: [UInt8], _ message: [UInt8],
        _ algorithm: SecKeyAlgorithm
    ) -> Bool {
        guard let exponent = key.string(limit: 9).flatMap(positive),
            let modulus = key.string(limit: maxRSABits / 8 + 1).flatMap(positive), key.isAtEnd,
            exponent.count <= 8, exponent != [1], exponent[exponent.count - 1] & 1 == 1
        else { return false }
        let bits = modulus.count * 8 - modulus[0].leadingZeroBitCount
        guard bits >= minRSABits, bits <= maxRSABits, value.count <= modulus.count else {
            return false
        }
        // PKCS#1 `RSAPublicKey`: SEQUENCE { modulus INTEGER, publicExponent INTEGER }.
        let der = element(0x30, integer(modulus) + integer(exponent))
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        guard
            let publicKey = SecKeyCreateWithData(
                Data(der) as CFData, attributes as CFDictionary, nil)
        else { return false }
        // A server may leave out leading zero bytes of the signature.
        let padded = [UInt8](repeating: 0, count: modulus.count - value.count) + value
        return SecKeyVerifySignature(
            publicKey, algorithm, Data(message) as CFData, Data(padded) as CFData, nil)
    }

    private static func integer(_ magnitude: [UInt8]) -> [UInt8] {
        element(0x02, (magnitude[0] >= 0x80 ? [0] : []) + magnitude)
    }

    /// One DER element with a definite length.
    private static func element(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        guard body.count >= 0x80 else { return [tag, UInt8(body.count)] + body }
        var length: [UInt8] = []
        var rest = body.count
        while rest > 0 {
            length.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        }
        return [tag, 0x80 | UInt8(length.count)] + length + body
    }
}
