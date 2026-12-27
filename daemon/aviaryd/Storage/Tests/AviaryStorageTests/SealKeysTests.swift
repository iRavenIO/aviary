import AviaryKit
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// The seal keys, their store and the `key-made` entries. No test
/// touches the Keychain; every store here is in memory.
@Suite struct SealKeysTests {
    private func open() throws -> (AviaryDatabase, URL) {
        let home = try makeTemporaryHome()
        return (try AviaryDatabase(folder: DataFolder.open(home: home)), home)
    }

    @Test func newKeysAreStoredInTheirForms() throws {
        let store = InMemorySealKeyStore()
        let (keys, made) = try SealKeys.loadOrCreate(from: store)
        #expect(made == [.mlDsa87, .ecdsaP384])
        #expect(try store.read(.mlDsa87)?.count == 32)
        #expect(try store.read(.p384)?.count == 48)
        let seal = try Seal.make(
            SealBody(deviceId: "d", scope: .install, runId: nil, head: "h", seq: 1, ts: 1),
            signers: keys.signers)
        _ = try Seal.verify(seal, policy: .hybrid, keys: keys.verifyingKeys)
    }

    @Test func aKeySurvivesAReopenOfTheStore() throws {
        let store = InMemorySealKeyStore()
        let first = try SealKeys.loadOrCreate(from: store).keys
        let (second, made) = try SealKeys.loadOrCreate(from: store)
        #expect(made.isEmpty)
        #expect(second.mlDsa87.keyId == first.mlDsa87.keyId)
        #expect(second.p384.keyId == first.p384.keyId)
        // A seal made before the reopen verifies with the keys read after it.
        let seal = try Seal.make(
            SealBody(deviceId: "d", scope: .install, runId: nil, head: "h", seq: 1, ts: 1),
            signers: first.signers)
        _ = try Seal.verify(seal, policy: .hybrid, keys: second.verifyingKeys)
    }

    @Test func aNewKeyWritesKeyMade() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = InMemorySealKeyStore()
        let keys = try await SealKeys.prepare(store: store, database: db, ts: 500)
        let entries = try await db.read { try InstallLog.entries(in: $0) }
        #expect(entries.map(\.kind) == [.keyMade, .keyMade])
        let bodies = try entries.map { entry -> [String: JSONValue] in
            guard case .object(let m) = try CanonicalJSON.parseStrict(entry.body) else {
                return [:]
            }
            return m
        }
        #expect(bodies[0]["alg"] == .string("ml-dsa-87"))
        #expect(bodies[0]["key_id"] == .string(keys.mlDsa87.keyId))
        #expect(bodies[1]["alg"] == .string("ecdsa-p384-sha384"))
        #expect(bodies[1]["key_id"] == .string(keys.p384.keyId))
        #expect(
            bodies[0]["public_key"]
                == .string(keys.mlDsa87.verifyingKey.rawRepresentation.base64EncodedString()))
        // The logged public keys verify the installation's seals.
        let check = try await db.read {
            try SealKeys.checkLoggedKeys(in: $0, trusted: keys.verifyingKeys)
        }
        let logged = check.trusted
        #expect(logged.map(\.keyId) == [keys.mlDsa87.keyId, keys.p384.keyId])
        #expect(check.untrusted.isEmpty)
        let seal = try Seal.make(
            SealBody(deviceId: "d", scope: .install, runId: nil, head: "h", seq: 1, ts: 1),
            signers: keys.signers)
        _ = try Seal.verify(seal, policy: .hybrid, keys: logged)
        #expect(try await db.read { try InstallLog.verify(in: $0) } == nil)

        // A second start with the same keys logs nothing more.
        _ = try await SealKeys.prepare(store: store, database: db, ts: 600)
        #expect(try await db.read { try InstallLog.entries(in: $0) }.count == 2)
    }

    @Test func aMissingKeyAtStartIsMadeAndLogged() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = InMemorySealKeyStore()
        // Only the ML-DSA-87 key is there, and it was never logged (a crash cut the write).
        try store.add(.mlDsa87, try MLDSA87.PrivateKey().seedRepresentation)
        let keys = try await SealKeys.prepare(store: store, database: db)
        #expect(try store.read(.p384) != nil)
        let ids = try await db.read { try SealKeys.loggedKeyIds(in: $0) }
        #expect(ids == [keys.mlDsa87.keyId, keys.p384.keyId])
    }

    // Security negative: a corrupt stored key is an error and is never overwritten, so earlier
    // seals stay verifiable by the key they name.
    @Test func aCorruptKeyIsRefusedAndKept() throws {
        let store = InMemorySealKeyStore()
        let bad = Data(repeating: 1, count: 31)
        try store.add(.mlDsa87, bad)
        #expect(throws: SealKeyError.corrupt(.mlDsa87)) {
            try SealKeys.loadOrCreate(from: store)
        }
        #expect(try store.read(.mlDsa87) == bad)

        let storeP = InMemorySealKeyStore()
        try storeP.add(.mlDsa87, try MLDSA87.PrivateKey().seedRepresentation)
        // 48 zero bytes are not a valid P-384 scalar.
        try storeP.add(.p384, Data(count: 48))
        #expect(throws: SealKeyError.corrupt(.p384)) {
            try SealKeys.loadOrCreate(from: storeP)
        }
        #expect(try storeP.read(.p384) == Data(count: 48))
    }

    // Security negative: the store never replaces a key.
    @Test func theStoreNeverReplacesAKey() throws {
        let store = InMemorySealKeyStore()
        try store.add(.p384, Data([1]))
        #expect(throws: SealKeyError.exists(.p384)) { try store.add(.p384, Data([2])) }
        #expect(try store.read(.p384) == Data([1]))
    }

    // Security negative: a `key-made` entry whose public key does not match its key_id gives
    // the verifier no key.
    @Test func aLoggedKeyWithAWrongIdIsSkipped() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        let key = MLDSA87SealSigner(try MLDSA87.PrivateKey())
        let other = MLDSA87SealSigner(try MLDSA87.PrivateKey())
        try await db.write { conn in
            try InstallLog.append(
                kind: .keyMade, runId: nil,
                body: .object([
                    "alg": .string("ml-dsa-87"), "key_id": .string(key.keyId),
                    "public_key": .string(
                        other.verifyingKey.rawRepresentation.base64EncodedString()),
                ]),
                in: conn)
        }
        let check = try await db.read {
            try SealKeys.checkLoggedKeys(
                in: $0, trusted: [key.verifyingKey, other.verifyingKey])
        }
        #expect(check.trusted.isEmpty)
        #expect(check.untrusted.count == 1)
    }

    // Security negative : a key someone added to the database as
    // `key-made` is reported and never used, so seals made with it do not verify.
    @Test func aLoggedKeyThatIsNotTrustedIsNeverUsed() async throws {
        let (db, home) = try open()
        defer { try? FileManager.default.removeItem(at: home) }
        let keys = try await SealKeys.prepare(store: InMemorySealKeyStore(), database: db)
        let forger = try SealKeys.loadOrCreate(from: InMemorySealKeyStore()).keys
        try await db.write { conn in
            for key in forger.verifyingKeys {
                try InstallLog.append(
                    kind: .keyMade, runId: nil,
                    body: .object([
                        "alg": .string(key.algorithm.rawValue), "key_id": .string(key.keyId),
                        "public_key": .string(key.rawRepresentation.base64EncodedString()),
                    ]),
                    in: conn)
            }
        }
        let check = try await db.read {
            try SealKeys.checkLoggedKeys(in: $0, trusted: keys.verifyingKeys)
        }
        #expect(Set(check.trusted.map(\.keyId)) == Set(keys.verifyingKeys.map(\.keyId)))
        #expect(Set(check.untrusted) == Set(forger.verifyingKeys.map(\.keyId)))
        let forged = try Seal.make(
            SealBody(deviceId: "d", scope: .install, runId: nil, head: "h", seq: 1, ts: 1),
            signers: forger.signers)
        #expect(throws: (any Error).self) {
            try Seal.verify(forged, policy: .hybrid, keys: check.trusted)
        }
    }

    // A holder moves from pending to unavailable on the time limit, never back over
    // keys that came first, and to ready whenever the keys come.
    @Test func theHolderTimesOutOnlyWhilePending() throws {
        let keys = try SealKeys.loadOrCreate(from: InMemorySealKeyStore()).keys
        let holder = SealKeyHolder()
        #expect(holder.keys == nil)
        #expect(holder.timeOut(reason: "slow"))
        #expect(!holder.timeOut(reason: "again"))
        holder.set(.ready(keys))
        #expect(holder.keys != nil)
        #expect(!holder.timeOut(reason: "late"))
        #expect(holder.keys != nil)
    }
}
