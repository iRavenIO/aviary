import AviaryKit
import CryptoKit
import Foundation
import GRDB
import Synchronization

// The seal keys of an installation. An ML-DSA-87 key kept as
// its 32-byte seed and an ECDSA P-384 key kept as its 48-byte raw form. The store that keeps
// them in the Keychain is `KeychainSealKeyStore` in AviaryCredentials (that package imports this
// one, so the Keychain scope cannot be used from here). Tests inject `InMemorySealKeyStore`.

/// The account names of the two keys.
public enum SealKeyAccount: String, Sendable, CaseIterable {
    case mlDsa87 = "mldsa87"
    case p384
}

/// Keeps the private key bytes of the seal keys.
public protocol SealKeyStore: Sendable {
    /// The stored bytes, or nil when the key is not there.
    func read(_ account: SealKeyAccount) throws -> Data?
    /// Stores a new key. Never replaces one: a key that is there already is an error, so a
    /// fault can never overwrite the key earlier seals depend on.
    func add(_ account: SealKeyAccount, _ data: Data) throws
}

/// Why the seal keys cannot be used. The text names the account, never key bytes.
public enum SealKeyError: Error, Equatable, Sendable {
    /// The stored bytes do not form a key of the account's algorithm.
    case corrupt(SealKeyAccount)
    /// `add` found a key that is there already.
    case exists(SealKeyAccount)
    /// The store would need the person (a Keychain prompt, a refused access) and did not ask,
    /// with the status code. Seals are unavailable; never treated as a missing key.
    case unavailable(SealKeyAccount, Int32)
}

/// A store in memory, for tests and for a daemon with no Keychain.
public final class InMemorySealKeyStore: SealKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SealKeyAccount: Data] = [:]

    public init() {}

    public func read(_ account: SealKeyAccount) throws -> Data? {
        lock.withLock { items[account] }
    }

    public func add(_ account: SealKeyAccount, _ data: Data) throws {
        try lock.withLock {
            guard items[account] == nil else { throw SealKeyError.exists(account) }
            items[account] = data
        }
    }
}

/// The two signing keys of this installation.
public struct SealKeys: Sendable {
    /// The size of an ML-DSA-87 seed.
    public static let mlDsa87SeedSize = 32
    /// The size of a P-384 raw private key.
    public static let p384RawSize = 48

    public let mlDsa87: MLDSA87SealSigner
    public let p384: P384SealSigner
    /// The policy a seal is made and checked under: `log.sealPolicy`. `hybrid`
    /// unless the holder was told otherwise.
    public var policy: SealPolicy = .hybrid
    /// The marks every seal is held against. The daemon's keys always have them (`SealKeyLoader`);
    /// nil only in a tool or a test that seals a log of its own.
    public var marks: SealMarks?

    /// Both signers, ML-DSA-87 first.
    public var signers: [any SealSigner] { [mlDsa87, p384] }

    /// Both public keys.
    public var verifyingKeys: [SealVerifyingKey] { [mlDsa87.verifyingKey, p384.verifyingKey] }

    /// Reads both keys from `store`, making and storing a key that is missing. Returns the keys
    /// and the algorithms of the keys made now. A stored key that does not parse is an error and
    /// is left as it is.
    public static func loadOrCreate(from store: any SealKeyStore) throws
        -> (keys: SealKeys, made: [SealAlgorithm])
    {
        var made: [SealAlgorithm] = []

        let mlDsa: MLDSA87.PrivateKey
        if let seed = try store.read(.mlDsa87) {
            guard seed.count == mlDsa87SeedSize,
                let key = try? MLDSA87.PrivateKey(seedRepresentation: seed, publicKey: nil)
            else { throw SealKeyError.corrupt(.mlDsa87) }
            mlDsa = key
        } else {
            let key = try MLDSA87.PrivateKey()
            try store.add(.mlDsa87, key.seedRepresentation)
            mlDsa = key
            made.append(.mlDsa87)
        }

        let p384: P384.Signing.PrivateKey
        if let raw = try store.read(.p384) {
            guard raw.count == p384RawSize,
                let key = try? P384.Signing.PrivateKey(rawRepresentation: raw)
            else { throw SealKeyError.corrupt(.p384) }
            p384 = key
        } else {
            let key = P384.Signing.PrivateKey()
            try store.add(.p384, key.rawRepresentation)
            p384 = key
            made.append(.ecdsaP384)
        }

        return (SealKeys(mlDsa87: MLDSA87SealSigner(mlDsa), p384: P384SealSigner(p384)), made)
    }

    /// Loads or makes the keys, then writes a `key-made` entry to `install_log` for each key whose
    /// `key_id` has none yet (a key made now, or one made before a crash cut the log write).
    /// The body holds `alg`, `key_id` and `public_key` (base64 of the raw form).
    public static func prepare(
        store: any SealKeyStore, database: AviaryDatabase,
        ts: EpochMicroseconds = Date().epochMicroseconds
    ) async throws -> SealKeys {
        let keys = try loadOrCreate(from: store).keys
        let publicKeys = keys.verifyingKeys
        try await database.write { conn in
            let logged = try loggedKeyIds(in: conn)
            for key in publicKeys where !logged.contains(key.keyId) {
                try InstallLog.append(
                    kind: .keyMade, runId: nil,
                    body: .object([
                        "alg": .string(key.algorithm.rawValue),
                        "key_id": .string(key.keyId),
                        "public_key": .string(key.rawRepresentation.base64EncodedString()),
                    ]),
                    ts: ts, in: conn)
            }
        }
        return keys
    }

    /// The `key_id` of every `key-made` entry.
    public static func loggedKeyIds(in db: GRDB.Database) throws -> Set<String> {
        let bodies = try Data.fetchAll(
            db, sql: "SELECT body FROM install_log WHERE kind = ?",
            arguments: [InstallLogKind.keyMade.rawValue])
        var ids = Set<String>()
        for body in bodies {
            if case .object(let members)? = try? CanonicalJSON.parseStrict(body),
                case .string(let id)? = members["key_id"]
            {
                ids.insert(id)
            }
        }
        return ids
    }

    /// The `key-made` entries held against `trusted`, the public keys of the daemon's
    /// own key store (never the database's). Only a logged key that is also trusted is
    /// returned for use; a logged key that is not trusted, or whose entry does not parse or
    /// whose `key_id` is not its key's, is reported by its `key_id` (or the entry's id).
    public static func checkLoggedKeys(in db: GRDB.Database, trusted: [SealVerifyingKey]) throws
        -> LoggedKeyCheck
    {
        let rows = try Row.fetchAll(
            db, sql: "SELECT id, body FROM install_log WHERE kind = ? ORDER BY id",
            arguments: [InstallLogKind.keyMade.rawValue])
        let trustedIds = Set(trusted.map(\.keyId))
        var check = LoggedKeyCheck(trusted: [], untrusted: [])
        for row in rows {
            let body: Data = row["body"]
            guard case .object(let members)? = try? CanonicalJSON.parseStrict(body),
                case .string(let algText)? = members["alg"],
                let alg = SealAlgorithm(rawValue: algText),
                case .string(let id)? = members["key_id"],
                case .string(let text)? = members["public_key"],
                let raw = Data(base64Encoded: text),
                let key = try? SealVerifyingKey(algorithm: alg, rawRepresentation: raw),
                key.keyId == id
            else {
                check.untrusted.append("install log entry \(row["id"] as Int64)")
                continue
            }
            if trustedIds.contains(id) {
                if !check.trusted.contains(where: { $0.keyId == id }) { check.trusted.append(key) }
            } else {
                check.untrusted.append(id)
            }
        }
        return check
    }
}

/// The logged keys held against the trusted ones.
public struct LoggedKeyCheck: Sendable {
    /// Logged keys that are also in the trusted set.
    public var trusted: [SealVerifyingKey]
    /// Logged keys that are not trusted, by `key_id`, or a bad entry by its id. Reported, never
    /// used to verify.
    public var untrusted: [String]
}

/// Where the daemon's seal keys stand.
public enum SealKeyState: Sendable {
    /// The Keychain has not answered yet. Nothing is sealed and nothing is noted.
    case pending
    /// The keys are loaded.
    case ready(SealKeys)
    /// The keys cannot be used, with the reason. Runs get `seal unavailable`.
    case unavailable(String)
}

/// The daemon's seal keys, loaded off the start path. The Keychain is read in a task
/// with a time limit; until it answers the state is `pending`, then `unavailable` when the time
/// limit passes, and `ready` whenever the keys arrive, even late.
public final class SealKeyHolder: Sendable {
    private let state: Mutex<SealKeyState>
    private let sealPolicy = Mutex<SealPolicy>(.hybrid)

    public init(_ state: SealKeyState = .pending) { self.state = Mutex(state) }

    /// Sets `log.sealPolicy`: the keys this holder hands out carry it.
    public func setPolicy(_ policy: SealPolicy) { sealPolicy.withLock { $0 = policy } }

    public var current: SealKeyState {
        let policy = sealPolicy.withLock { $0 }
        return state.withLock {
            guard case .ready(var keys) = $0 else { return $0 }
            keys.policy = policy
            return .ready(keys)
        }
    }

    /// The keys when they are ready.
    public var keys: SealKeys? {
        if case .ready(let keys) = current { return keys }
        return nil
    }

    public func set(_ new: SealKeyState) { state.withLock { $0 = new } }

    /// Moves `pending` to `unavailable(reason)`. False when the state was not pending (the
    /// keys came, or a fault was set first), so the caller notes nothing.
    public func timeOut(reason: String) -> Bool {
        state.withLock {
            guard case .pending = $0 else { return false }
            $0 = .unavailable(reason)
            return true
        }
    }
}
