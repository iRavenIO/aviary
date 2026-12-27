import CryptoKit
import Foundation

@testable import AviaryKit
@testable import AviaryStorage

/// A pair of seal keys for the record vectors. They are made from a text that stands here, so
/// everybody has them: test keys, worth nothing anywhere else.
struct VectorKeys: Sendable {
    let name: String
    let seed: Data
    let p384Raw: Data
    let keys: SealKeys

    init(_ name: String) throws {
        self.name = name
        let label = "Aviary record vectors, test key \(name), not a secret: "
        seed = Data(SHA256.hash(data: Data((label + "ml-dsa-87").utf8)))
        p384Raw = Data(SHA384.hash(data: Data((label + "p384").utf8)))
        let store = InMemorySealKeyStore()
        try store.add(.mlDsa87, seed)
        try store.add(.p384, p384Raw)
        keys = try SealKeys.loadOrCreate(from: store).keys
    }

    var logKeys: [LogKey] { LogKeysReply(keys.verifyingKeys).keys }

    /// The line of `test-keys.json`.
    var json: JSONValue {
        .object([
            "name": .string(name), "ml_dsa_87_seed": .string(seed.base64EncodedString()),
            "p384_private_key": .string(p384Raw.base64EncodedString()),
            "public_keys": .array(
                logKeys.map {
                    .object([
                        "alg": .string($0.alg), "key_id": .string($0.keyId),
                        "public_key": .string($0.publicKey),
                    ])
                }),
        ])
    }
}

/// The signatures of the vectors, `signatures.json`. Both algorithms sign with random numbers, so
/// a new signature never has the bytes of the last one. The first signature of a message is kept
/// here and used again for as long as it verifies; that is what lets every other file repeat.
final class SignatureBook: @unchecked Sendable {
    struct Entry: Equatable {
        var alg: String
        var keyId: String
        var message: String
        /// The ML-DSA context, which no honest seal has.
        var context: String
        var sig: Data

        var name: [String] { [message, context, alg, keyId] }
        var json: JSONValue {
            var members: [String: JSONValue] = [
                "alg": .string(alg), "key_id": .string(keyId), "message": .string(message),
                "sig": .string(sig.base64EncodedString()),
            ]
            if !context.isEmpty { members["context"] = .string(context) }
            return .object(members)
        }

        init(alg: String, keyId: String, message: String, context: String, sig: Data) {
            self.alg = alg
            self.keyId = keyId
            self.message = message
            self.context = context
            self.sig = sig
        }

        init?(_ json: JSONValue) {
            guard case .object(let m) = json, case .string(let alg)? = m["alg"],
                case .string(let keyId)? = m["key_id"], case .string(let message)? = m["message"],
                case .string(let text)? = m["sig"], let sig = Data(base64Encoded: text)
            else { return nil }
            var context = ""
            if case .string(let named)? = m["context"] { context = named }
            self.init(alg: alg, keyId: keyId, message: message, context: context, sig: sig)
        }

        func isValid(_ signers: [VectorKeys]) -> Bool {
            let data = Data(message.utf8)
            for pair in signers {
                if pair.keys.mlDsa87.keyId == keyId, alg == SealAlgorithm.mlDsa87.rawValue {
                    return pair.keys.mlDsa87.key.publicKey.isValidSignature(
                        sig, for: data, context: Data(context.utf8))
                }
                if pair.keys.p384.keyId == keyId, alg == SealAlgorithm.ecdsaP384.rawValue {
                    return context.isEmpty && pair.keys.p384.verifyingKey.isValid(sig, for: data)
                }
            }
            return false
        }
    }

    private let kept: [[String]: Entry]
    private let signers: [VectorKeys]
    private let lock = NSLock()
    private var used: [[String]: Entry] = [:]
    /// How many signatures had to be made, because none was kept for the message.
    private(set) var made = 0

    init(kept: [Entry], signers: [VectorKeys]) {
        self.kept = Dictionary(kept.map { ($0.name, $0) }, uniquingKeysWith: { one, _ in one })
        self.signers = signers
    }

    var entries: [Entry] {
        lock.withLock { used.values.sorted { $0.name.lexicographicallyPrecedes($1.name) } }
    }

    func signature(
        alg: SealAlgorithm, keyId: String, message: Data, context: String, make: () throws -> Data
    ) throws -> Data {
        var entry = Entry(
            alg: alg.rawValue, keyId: keyId, message: String(decoding: message, as: UTF8.self),
            context: context, sig: Data())
        return try lock.withLock {
            if let have = used[entry.name] { return have.sig }
            if let have = kept[entry.name], have.isValid(signers) {
                entry = have
            } else {
                entry.sig = try make()
                made += 1
            }
            used[entry.name] = entry
            return entry.sig
        }
    }
}

/// A signer of the product whose signatures go through the book. `change` alters the message
/// first, for the seals that were signed over something else than a seal.
struct BookSigner: SealSigner {
    let book: SignatureBook
    let pair: VectorKeys
    let algorithm: SealAlgorithm
    var context = ""
    var change: @Sendable (Data) -> Data = { $0 }

    var keyId: String {
        algorithm == .mlDsa87 ? pair.keys.mlDsa87.keyId : pair.keys.p384.keyId
    }

    func sign(_ message: Data) throws -> Data {
        let message = change(message)
        return try book.signature(
            alg: algorithm, keyId: keyId, message: message, context: context
        ) {
            switch algorithm {
            case .mlDsa87 where context.isEmpty: return try pair.keys.mlDsa87.sign(message)
            case .mlDsa87:
                return try pair.keys.mlDsa87.key.signature(
                    for: message, context: Data(context.utf8))
            case .ecdsaP384: return try pair.keys.p384.sign(message)
            }
        }
    }
}
