import CryptoKit
import Foundation

// The seal of a chain head (local log design). A seal
// is strict canonical JSON. Each signature is over the text `aviary-seal/v1\n` followed by the
// canonical bytes of the seal without its `signatures` member. No Keychain here: the caller
// passes the signing keys and the known public keys.

/// The signature algorithms a seal may name. An unknown name in a seal is ignored.
public enum SealAlgorithm: String, Sendable, CaseIterable {
    case mlDsa87 = "ml-dsa-87"
    case ecdsaP384 = "ecdsa-p384-sha384"
}

/// What the verifier requires. Both require a valid ML-DSA-87 signature, so a seal with
/// only classical signatures fails both.
public enum SealPolicy: String, Sendable, CaseIterable {
    /// ML-DSA-87 and ECDSA P-384, each valid and by a known key.
    case hybrid
    /// ML-DSA-87, valid and by a known key.
    case pq
}

/// Whether a seal covers one run's chain or the installation log.
public enum SealScope: String, Sendable, CaseIterable {
    case run
    case install
}

/// Why a seal does not verify. The text names no key or signature bytes.
public enum SealError: Error, Equatable, Sendable {
    /// The bytes are not strict canonical JSON, or a member is missing or of the wrong type.
    case malformed(String)
    /// The `schema` member is not `aviary-seal/v1`.
    case wrongSchema
    /// A signature by a known key does not match the seal.
    case badSignature(alg: String, keyId: String)
    /// The policy is not met by the valid signatures of known keys.
    case policyNotMet(SealPolicy)
    /// A signer failed.
    case signingFailed(String)
}

/// The signed part of a seal: every member except `signatures`.
public struct SealBody: Sendable, Equatable {
    public static let schema = "aviary-seal/v1"

    public let deviceId: String
    public let scope: SealScope
    /// Present for scope `run`, absent for scope `install`.
    public let runId: String?
    /// The chain head this seal names, as `sha384:<hex>`.
    public let head: String
    /// The number of records covered.
    public let seq: Int64
    /// Microseconds since the epoch.
    public let ts: Int64
    public let policy: SealPolicy

    public init(
        deviceId: String, scope: SealScope, runId: String?, head: String, seq: Int64, ts: Int64,
        policy: SealPolicy = .hybrid
    ) {
        self.deviceId = deviceId
        self.scope = scope
        self.runId = runId
        self.head = head
        self.seq = seq
        self.ts = ts
        self.policy = policy
    }

    /// The members of the signed part.
    func members() throws -> [String: JSONValue] {
        guard (scope == .run) == (runId != nil) else {
            throw SealError.malformed("run_id must be present exactly for scope run")
        }
        guard let seqValue = Self.integer(seq), let tsValue = Self.integer(ts), seq >= 0 else {
            throw SealError.malformed("seq or ts is out of range")
        }
        var members: [String: JSONValue] = [
            "schema": .string(Self.schema),
            "device_id": .string(deviceId),
            "scope": .string(scope.rawValue),
            "head": .string(head),
            "seq": seqValue,
            "ts": tsValue,
            "policy": .string(policy.rawValue),
        ]
        if let runId { members["run_id"] = .string(runId) }
        return members
    }

    static func integer(_ value: Int64) -> JSONValue? {
        guard Double(value.magnitude) <= CanonicalJSON.maxStrictInteger else { return nil }
        return .number(Double(value))
    }
}

/// One entry of a seal's `signatures` list.
public struct SealSignature: Sendable, Equatable {
    public let alg: String
    public let keyId: String
    /// The signature bytes, base64 in the seal.
    public let sig: Data
}

/// A private key that can sign a seal.
public protocol SealSigner: Sendable {
    var algorithm: SealAlgorithm { get }
    var keyId: String { get }
    func sign(_ message: Data) throws -> Data
}

/// A public key the verifier knows.
public struct SealVerifyingKey: Sendable {
    enum Key: @unchecked Sendable {
        case mlDsa87(MLDSA87.PublicKey)
        case p384(P384.Signing.PublicKey)
    }

    let key: Key
    public let algorithm: SealAlgorithm
    public let keyId: String
    /// The raw form of the public key (the form `keyId` is the digest of).
    public let rawRepresentation: Data

    public init(mlDsa87 key: MLDSA87.PublicKey) {
        self.key = .mlDsa87(key)
        algorithm = .mlDsa87
        rawRepresentation = key.rawRepresentation
        keyId = Seal.keyId(ofRaw: rawRepresentation)
    }

    public init(p384 key: P384.Signing.PublicKey) {
        self.key = .p384(key)
        algorithm = .ecdsaP384
        rawRepresentation = key.rawRepresentation
        keyId = Seal.keyId(ofRaw: rawRepresentation)
    }

    /// A key from its algorithm and raw form, as logged in `key-made`.
    public init(algorithm: SealAlgorithm, rawRepresentation raw: Data) throws {
        switch algorithm {
        case .mlDsa87: self.init(mlDsa87: try MLDSA87.PublicKey(rawRepresentation: raw))
        case .ecdsaP384: self.init(p384: try P384.Signing.PublicKey(rawRepresentation: raw))
        }
    }

    func isValid(_ signature: Data, for message: Data) -> Bool {
        switch key {
        case .mlDsa87(let key):
            return key.isValidSignature(signature, for: message)
        case .p384(let key):
            guard let parsed = try? P384.Signing.ECDSASignature(derRepresentation: signature)
            else { return false }
            return key.isValidSignature(parsed, for: message)
        }
    }
}

/// An ML-DSA-87 signer.
public struct MLDSA87SealSigner: SealSigner {
    let key: MLDSA87.PrivateKey
    public let algorithm = SealAlgorithm.mlDsa87
    public let keyId: String

    public init(_ key: MLDSA87.PrivateKey) {
        self.key = key
        keyId = Seal.keyId(ofRaw: key.publicKey.rawRepresentation)
    }

    public var verifyingKey: SealVerifyingKey { SealVerifyingKey(mlDsa87: key.publicKey) }

    public func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
}

/// An ECDSA P-384 signer (SHA-384, DER signatures).
public struct P384SealSigner: SealSigner {
    let key: P384.Signing.PrivateKey
    public let algorithm = SealAlgorithm.ecdsaP384
    public let keyId: String

    public init(_ key: P384.Signing.PrivateKey) {
        self.key = key
        keyId = Seal.keyId(ofRaw: key.publicKey.rawRepresentation)
    }

    public var verifyingKey: SealVerifyingKey { SealVerifyingKey(p384: key.publicKey) }

    public func sign(_ message: Data) throws -> Data {
        try key.signature(for: message).derRepresentation
    }
}

public enum Seal {
    /// The prefix of every signed message.
    public static let domain = Data("aviary-seal/v1\n".utf8)

    /// The most bytes of a seal, and the most entries of its `signatures`. A stranger can write a
    /// seal into an export file, and every signature that fits hashes the whole seal again. A seal
    /// that Aviary makes has two signatures and about 7 KB.
    static let maxBytes = 65_536
    static let maxSignatures = 16

    /// `sha384:<hex>` of a public key's raw form.
    public static func keyId(ofRaw raw: Data) -> String {
        "sha384:" + SHA384.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    }

    /// The bytes each signer signs: the domain text and the canonical signed part.
    public static func message(for body: SealBody) throws -> Data {
        message(members: try body.members())
    }

    static func message(members: [String: JSONValue]) -> Data {
        var data = domain
        // The members were checked when built or parsed, so strict encoding cannot fail here.
        data.append((try? CanonicalJSON.encodeStrict(.object(members))) ?? Data())
        return data
    }

    /// The canonical seal: the body and one signature per signer, in the signers' order.
    public static func make(_ body: SealBody, signers: [any SealSigner]) throws -> Data {
        let members = try body.members()
        let message = message(members: members)
        var signatures: [JSONValue] = []
        for signer in signers {
            let sig: Data
            do { sig = try signer.sign(message) } catch {
                throw SealError.signingFailed(signer.algorithm.rawValue)
            }
            signatures.append(
                .object([
                    "alg": .string(signer.algorithm.rawValue),
                    "key_id": .string(signer.keyId),
                    "sig": .string(sig.base64EncodedString()),
                ]))
        }
        var all = members
        all["signatures"] = .array(signatures)
        do { return try CanonicalJSON.encodeStrict(.object(all)) } catch {
            throw SealError.malformed("the seal is not strict canonical JSON")
        }
    }

    /// Verifies a seal under `policy` with the known public keys and returns its body.
    ///
    /// A signature with an unknown `alg`, or by a key that is not in `keys`, is ignored. A
    /// signature with a known `alg` by a known key that does not verify fails the whole seal.
    /// The seal's own `policy` member never lowers the verifier's policy.
    public static func verify(
        _ data: Data, policy: SealPolicy, keys: [SealVerifyingKey]
    ) throws -> SealBody {
        try verify(data, policy: policy, keys: keys) { $0.isValid($1, for: $2) }
    }

    /// `check` holds one signature against a message. A test counts the calls with it.
    static func verify(
        _ data: Data, policy: SealPolicy, keys: [SealVerifyingKey],
        check: (SealVerifyingKey, Data, Data) -> Bool
    ) throws -> SealBody {
        try verify(data, policy: policy, key: { id in keys.first { $0.keyId == id } }, check: check)
    }

    /// `key` finds a key by its id. A log has many seals and a file can bring many keys, so the
    /// verifier of a log looks into a dictionary.
    static func verify(
        _ data: Data, policy: SealPolicy, key find: (String) -> SealVerifyingKey?,
        check: (SealVerifyingKey, Data, Data) -> Bool
    ) throws -> SealBody {
        guard data.count <= maxBytes else { throw SealError.malformed("too large") }
        let parsed: JSONValue
        do { parsed = try CanonicalJSON.parseStrict(data) } catch {
            throw SealError.malformed("not strict JSON")
        }
        // Only the canonical form is accepted, so one seal has one byte form.
        guard (try? CanonicalJSON.encodeStrict(parsed)) == data else {
            throw SealError.malformed("not in canonical form")
        }
        guard case .object(var members) = parsed else { throw SealError.malformed("not an object") }
        guard case .array(let list)? = members.removeValue(forKey: "signatures") else {
            throw SealError.malformed("signatures")
        }
        guard list.count <= maxSignatures else {
            throw SealError.malformed("too many signatures")
        }
        let body = try parseBody(members)
        let message = message(members: members)

        var valid = Set<SealAlgorithm>()
        for entry in list {
            let signature = try parseSignature(entry)
            guard let alg = SealAlgorithm(rawValue: signature.alg) else { continue }
            guard let key = find(signature.keyId), key.algorithm == alg else { continue }
            guard check(key, signature.sig, message) else {
                throw SealError.badSignature(alg: signature.alg, keyId: signature.keyId)
            }
            valid.insert(alg)
        }
        let needed: Set<SealAlgorithm> =
            switch policy {
            case .hybrid: [.mlDsa87, .ecdsaP384]
            case .pq: [.mlDsa87]
            }
        guard needed.isSubset(of: valid) else { throw SealError.policyNotMet(policy) }
        return body
    }

    static func parseBody(_ members: [String: JSONValue]) throws -> SealBody {
        let allowed: Set<String> = [
            "schema", "device_id", "scope", "run_id", "head", "seq", "ts", "policy",
        ]
        guard Set(members.keys).isSubset(of: allowed) else {
            throw SealError.malformed("unknown member")
        }
        guard case .string(let schema)? = members["schema"] else {
            throw SealError.malformed("schema")
        }
        guard schema == SealBody.schema else { throw SealError.wrongSchema }
        guard case .string(let deviceId)? = members["device_id"] else {
            throw SealError.malformed("device_id")
        }
        guard case .string(let scopeText)? = members["scope"],
            let scope = SealScope(rawValue: scopeText)
        else { throw SealError.malformed("scope") }
        var runId: String?
        if let value = members["run_id"] {
            guard case .string(let text) = value else { throw SealError.malformed("run_id") }
            runId = text
        }
        guard case .string(let head)? = members["head"] else { throw SealError.malformed("head") }
        guard case .number(let seq)? = members["seq"], let seqInt = Int64(exactly: seq) else {
            throw SealError.malformed("seq")
        }
        guard case .number(let ts)? = members["ts"], let tsInt = Int64(exactly: ts) else {
            throw SealError.malformed("ts")
        }
        guard case .string(let policyText)? = members["policy"],
            let policy = SealPolicy(rawValue: policyText)
        else { throw SealError.malformed("policy") }
        let body = SealBody(
            deviceId: deviceId, scope: scope, runId: runId, head: head, seq: seqInt, ts: tsInt,
            policy: policy)
        // Checks the run_id rule and the ranges, as for a seal being made.
        _ = try body.members()
        return body
    }

    static func parseSignature(_ value: JSONValue) throws -> SealSignature {
        guard case .object(let members) = value, members.count == 3,
            case .string(let alg)? = members["alg"],
            case .string(let keyId)? = members["key_id"],
            case .string(let text)? = members["sig"],
            let sig = Data(base64Encoded: text), sig.base64EncodedString() == text
        else { throw SealError.malformed("signature entry") }
        return SealSignature(alg: alg, keyId: keyId, sig: sig)
    }
}
